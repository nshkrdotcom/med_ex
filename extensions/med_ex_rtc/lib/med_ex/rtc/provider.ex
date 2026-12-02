defmodule MedEx.RTC.Provider do
  @moduledoc """
  Concrete owner-bound send-only Opus/WebRTC peer. The opaque handle exposes only
  `peer_ref/1` for matching `{:med_ex_rtc, peer_ref, state}` notifications. The
  owner supplies logical emitted sequence and elapsed 48 kHz media ticks; this
  boundary alone performs modulo conversion. A caller-local monotonic deadline
  is checked immediately before transport submission. Unknown sends retire the
  peer; already submitted packets cannot be recalled. An optional explicit
  owner lease separates peer lifetime from per-packet freshness.
  """
  use GenServer, restart: :temporary
  alias ExRTP.Packet
  alias ExWebRTC.{MediaStreamTrack, PeerConnection, SessionDescription}
  @enforce_keys [:pid, :ref, :owner, :completion]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{
            pid: pid(),
            ref: reference(),
            owner: pid(),
            completion: reference()
          }
  @negotiation_ms 10_000
  @gathering_ms 5_000
  @operation_ms 1_000
  @close_ms 3_000
  @max_sdp 65_536

  def answer(offer, opts) when is_binary(offer) and is_list(opts) do
    with :ok <- validate_options(opts),
         :ok <- offer(offer),
         owner = opts[:owner],
         ref = make_ref(),
         completion = :atomics.new(1, signed: false),
         {:ok, pid} <-
           start_peer(%{
             owner: owner,
             caller: self(),
             ref: ref,
             completion: completion,
             offer: offer,
             options: opts,
             deadline: startup_deadline(opts)
           }) do
      handle = %__MODULE__{pid: pid, ref: ref, owner: owner, completion: completion}

      try do
        case GenServer.call(pid, {:answer, ref}, @operation_ms) do
          {:ok, sdp} ->
            {:ok, handle, sdp}

          _ ->
            retire(handle)
            {:error, {:outcome_unknown, :rtc_close_failed}}
        end
      catch
        :exit, _ ->
          retire(handle)
          {:error, {:outcome_unknown, :rtc_close_failed}}
      end
    end
  end

  def answer(_, _), do: {:error, :invalid_offer_or_options}

  def peer_ref(%__MODULE__{ref: ref}), do: ref

  def send_opus(%__MODULE__{owner: owner} = peer, packet, sequence, media_tick, deadline)
      when owner == self() do
    if valid_packet?(packet, sequence, media_tick) and is_integer(deadline) do
      remaining = deadline - now()

      if remaining > 0 do
        GenServer.call(
          peer.pid,
          {:send_opus, peer.ref, packet, sequence, media_tick, deadline},
          min(remaining, @operation_ms)
        )
      else
        {:error, {:not_committed, :expired}}
      end
    else
      {:error, {:not_committed, :invalid_packet}}
    end
  catch
    :exit, _ ->
      retire(peer)
      {:error, {:outcome_unknown, :rtc_call_failed}}
  end

  def send_opus(%__MODULE__{}, _, _, _, _), do: {:error, :not_owner}
  def send_opus(_, _, _, _, _), do: {:error, :invalid_peer}

  @doc "Extend an explicit peer lease before it expires, without submitting media."
  def renew_lease(%__MODULE__{owner: owner} = peer, deadline) when owner == self() do
    if valid_lease?(deadline) do
      GenServer.call(peer.pid, {:renew_lease, peer.ref, deadline}, @operation_ms)
    else
      {:error, {:not_committed, :invalid_deadline}}
    end
  catch
    :exit, _ ->
      retire(peer)
      {:error, {:outcome_unknown, :rtc_call_failed}}
  end

  def renew_lease(%__MODULE__{}, _), do: {:error, :not_owner}
  def renew_lease(_, _), do: {:error, :invalid_peer}

  @doc "Close locally only after the peer and Provider exits have both been observed."
  def close(%__MODULE__{owner: owner} = peer) when owner == self() do
    deadline = now() + @close_ms
    monitor = Process.monitor(peer.pid)

    try do
      result =
        try do
          GenServer.call(peer.pid, {:close, peer.ref}, max(1, deadline - now()))
        catch
          :exit, _ -> :unknown
        end

      if result != :ok and Process.alive?(peer.pid), do: retire(peer)
      observe_close(peer, monitor, deadline)
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  def close(%__MODULE__{}), do: {:error, :not_owner}
  def close(_), do: {:error, :invalid_peer}

  defp startup_deadline(opts) do
    deadline = now() + @negotiation_ms
    min(deadline, Keyword.get(opts, :lease_deadline, deadline))
  end

  defp start_peer(initial) do
    # The watchdog includes negotiation, both physical stop waits and delivery.
    case GenServer.start_link(__MODULE__, initial, timeout: @negotiation_ms + @close_ms) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      {:error, :timeout} -> {:error, {:outcome_unknown, :rtc_close_failed}}
      result -> result
    end
  catch
    :exit, _ -> {:error, {:outcome_unknown, :rtc_close_failed}}
  end

  @impl true
  def init(initial) do
    case initialize(initial) do
      {:stop, reason} ->
        # Failed startup must return the refusal without sending the caller an exit.
        Process.unlink(initial.caller)
        {:stop, {:shutdown, reason}}

      success ->
        success
    end
  end

  defp initialize(initial) do
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(initial.owner)
    caller_ref = Process.monitor(initial.caller)

    if now() >= initial.deadline or not Process.alive?(initial.owner) do
      {:stop, :negotiation_abandoned}
    else
      options = [
        ice_servers:
          Enum.map(Keyword.get(initial.options, :ice_servers, []), &ice_server_options/1),
        ice_transport_policy: Keyword.get(initial.options, :ice_transport_policy, :all),
        audio_codecs: [:opus],
        video_codecs: [],
        controlling_process: self()
      ]

      case PeerConnection.start_link(options, timeout: @operation_ms) do
        {:ok, pc} -> initialize_peer(pc, initial, owner_ref, caller_ref)
        _ -> {:stop, {:outcome_unknown, :rtc_close_failed}}
      end
    end
  rescue
    _ -> {:stop, {:outcome_unknown, :rtc_close_failed}}
  end

  defp initialize_peer(pc, initial, owner_ref, caller_ref) do
    case negotiate(pc, initial, owner_ref, caller_ref) do
      {:ok, track_id, answer} ->
        state = %{
          owner: initial.owner,
          owner_ref: owner_ref,
          caller: initial.caller,
          caller_ref: caller_ref,
          ref: initial.ref,
          completion: initial.completion,
          cleanup: :pending,
          pc: pc,
          track_id: track_id,
          answer: answer,
          state: :connecting,
          leased: Keyword.has_key?(initial.options, :lease_deadline),
          expiry: nil
        }

        {:ok,
         if(state.leased,
           do: arm_expiry(state, initial.options[:lease_deadline]),
           else: state
         )}

      {:error, reason} ->
        case stop_pc(pc, initial.completion) do
          :ok -> {:stop, reason}
          error -> {:stop, elem(error, 1)}
        end
    end
  end

  defp negotiate(pc, initial, owner_ref, caller_ref) do
    track = MediaStreamTrack.new(:audio)

    with :ok <-
           startup_call(initial, fn ->
             PeerConnection.set_remote_description(pc, %SessionDescription{
               type: :offer,
               sdp: initial.offer
             })
           end),
         {:ok, sender} <- startup_call(initial, fn -> PeerConnection.add_track(pc, track) end),
         [transceiver] <- startup_call(initial, fn -> PeerConnection.get_transceivers(pc) end),
         true <- transceiver.sender.id == sender.id,
         :ok <-
           startup_call(initial, fn ->
             PeerConnection.set_transceiver_direction(pc, transceiver.id, :sendonly)
           end),
         {:ok, answer} <- startup_call(initial, fn -> PeerConnection.create_answer(pc) end),
         :ok <- startup_call(initial, fn -> PeerConnection.set_local_description(pc, answer) end),
         :ok <-
           await_gathering(
             pc,
             min(initial.deadline, now() + @gathering_ms),
             initial,
             owner_ref,
             caller_ref
           ),
         %SessionDescription{sdp: sdp} <-
           startup_call(initial, fn -> PeerConnection.get_local_description(pc) end),
         true <- String.contains?(sdp, "a=sendonly") and byte_size(sdp) <= @max_sdp do
      {:ok, track.id, sdp}
    else
      _ -> {:error, :negotiation_failed}
    end
  rescue
    _ -> {:error, :negotiation_failed}
  catch
    :exit, _ -> {:error, :negotiation_failed}
  end

  defp startup_call(initial, fun) do
    if startup_current?(initial) do
      result = fun.()
      if startup_current?(initial), do: result, else: {:error, :negotiation_abandoned}
    else
      {:error, :negotiation_abandoned}
    end
  end

  defp startup_current?(initial),
    do:
      now() < initial.deadline and Process.alive?(initial.owner) and
        Process.alive?(initial.caller)

  defp await_gathering(pc, deadline, initial, owner_ref, caller_ref) do
    cond do
      now() >= deadline ->
        {:error, :ice_gathering_timeout}

      startup_call(initial, fn -> PeerConnection.get_ice_gathering_state(pc) end) == :complete ->
        if now() < deadline, do: :ok, else: {:error, :ice_gathering_timeout}

      true ->
        receive do
          {:ex_webrtc, ^pc, {:ice_gathering_state_change, :complete}} ->
            if now() < deadline and startup_current?(initial),
              do: :ok,
              else: {:error, :ice_gathering_timeout}

          {:ex_webrtc, ^pc, {:connection_state_change, state}} when state in [:failed, :closed] ->
            {:error, :connection_failed}

          {:DOWN, ^owner_ref, :process, _, _} ->
            {:error, :owner_down}

          {:DOWN, ^caller_ref, :process, _, _} ->
            {:error, :caller_down}

          {:EXIT, ^pc, _} ->
            {:error, :peer_down}

          {:EXIT, caller, _} when caller == initial.caller ->
            {:error, :caller_down}
        after
          max(deadline - now(), 0) -> {:error, :ice_gathering_timeout}
        end
    end
  end

  @impl true
  def handle_call({:answer, ref}, {caller, _}, %{ref: ref, caller: caller} = s) do
    if lease_expired?(s),
      do: {:stop, :normal, {:error, :expired}, s},
      else: {:reply, {:ok, s.answer}, s}
  end

  def handle_call(_, {caller, _}, s) when caller != s.owner, do: {:reply, {:error, :not_owner}, s}

  def handle_call({:close, ref}, _, %{ref: ref} = s) do
    result = stop_pc(s.pc, s.completion)
    {:stop, :normal, result, %{s | cleanup: result}}
  end

  def handle_call({:renew_lease, ref, deadline}, _, %{ref: ref, leased: true} = s) do
    cond do
      lease_expired?(s) ->
        {:stop, :normal, {:error, {:not_committed, :expired}}, s}

      not valid_lease?(deadline) or deadline <= elem(s.expiry, 2) ->
        {:reply, {:error, {:not_committed, :invalid_deadline}}, s}

      true ->
        {:reply, :ok, arm_expiry(s, deadline)}
    end
  end

  def handle_call({:send_opus, ref, payload, sequence, tick, deadline}, _, %{ref: ref} = s) do
    cond do
      not valid_packet?(payload, sequence, tick) or not is_integer(deadline) ->
        {:reply, {:error, {:not_committed, :invalid_packet}}, s}

      lease_expired?(s) ->
        {:stop, :normal, {:error, {:not_committed, :expired}}, s}

      true ->
        send_packet(s, payload, sequence, tick, deadline)
    end
  end

  def handle_call(_, _, s), do: {:reply, {:error, :invalid_peer_operation}, s}

  defp send_packet(s, payload, sequence, tick, deadline) do
    deadline = if s.leased, do: min(deadline, elem(s.expiry, 2)), else: deadline

    cond do
      now() >= deadline ->
        if s.leased,
          do: {:reply, {:error, {:not_committed, :expired}}, s},
          else: {:stop, :normal, {:error, {:not_committed, :expired}}, s}

      s.state != :connected ->
        {:reply, {:error, {:not_committed, :not_connected}}, s}

      true ->
        finish_submission(s, deadline, submit(s, payload, sequence, tick, deadline))
    end
  end

  defp finish_submission(s, deadline, :ok) do
    next = if s.leased, do: s, else: arm_expiry(s, deadline)
    {:reply, :ok, next}
  end

  defp finish_submission(s, _, {:error, {:not_committed, _} = reason}),
    do: {:reply, {:error, reason}, s}

  defp finish_submission(s, _, {:error, reason}), do: {:stop, :normal, {:error, reason}, s}

  defp submit(s, payload, sequence, tick, deadline) do
    # ExWebRTC 0.18 send_rtp is a cast. Its public statistics query is a
    # same-sender ordering barrier; a matching RTP counter proves processing.
    before_count = sent_count(PeerConnection.get_stats(s.pc), s.track_id)

    if now() >= deadline do
      {:error, {:not_committed, :expired}}
    else
      packet =
        Packet.new(payload,
          sequence_number: rem(sequence, 65_536),
          timestamp: rem(tick, 4_294_967_296)
        )

      :ok = PeerConnection.send_rtp(s.pc, s.track_id, packet)
      after_count = sent_count(PeerConnection.get_stats(s.pc), s.track_id)

      if is_integer(before_count) and after_count == before_count + 1,
        do: :ok,
        else: {:error, {:outcome_unknown, :unconfirmed_submission}}
    end
  rescue
    _ -> {:error, {:outcome_unknown, :transport_failed}}
  catch
    :exit, _ -> {:error, {:outcome_unknown, :transport_failed}}
  end

  defp sent_count(stats, track) do
    Enum.find_value(stats, fn
      {_, %{type: :outbound_rtp, track_identifier: ^track, packets_sent: count}} -> count
      _ -> nil
    end)
  end

  @impl true
  def handle_info({:ex_webrtc, pc, {:connection_state_change, state}}, %{pc: pc} = s) do
    # Transport closure is not the cleanup-complete notification.
    if state != :closed, do: send(s.owner, {:med_ex_rtc, s.ref, state})

    if state in [:failed, :closed, :disconnected],
      do: {:stop, :normal, %{s | state: state}},
      else: {:noreply, %{s | state: state}}
  end

  def handle_info({:ex_webrtc, pc, _}, %{pc: pc} = s), do: {:noreply, s}

  def handle_info({:expiry, token}, %{expiry: {_, token, deadline}} = s) do
    if now() >= deadline, do: {:stop, :normal, s}, else: {:noreply, arm_expiry(s, deadline)}
  end

  def handle_info({:expiry, _}, s), do: {:noreply, s}
  def handle_info({:DOWN, ref, :process, _, _}, %{owner_ref: ref} = s), do: {:stop, :normal, s}
  def handle_info({:DOWN, ref, :process, _, _}, %{caller_ref: ref} = s), do: {:stop, :normal, s}
  def handle_info({:EXIT, pc, _}, %{pc: pc} = s), do: {:stop, :normal, s}
  def handle_info({:EXIT, caller, _}, %{caller: caller} = s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}

  defp lease_expired?(%{leased: true, expiry: {_, _, deadline}}), do: now() >= deadline
  defp lease_expired?(_), do: false

  defp arm_expiry(s, deadline) do
    if s.expiry, do: Process.cancel_timer(elem(s.expiry, 0))
    token = make_ref()

    %{
      s
      | expiry:
          {Process.send_after(self(), {:expiry, token}, max(deadline - now(), 0)), token,
           deadline}
    }
  end

  @impl true
  def terminate(_, s) do
    if s.expiry, do: Process.cancel_timer(elem(s.expiry, 0))
    result = if s.cleanup == :pending, do: stop_pc(s.pc, s.completion), else: s.cleanup

    if result == :ok and Process.alive?(s.owner),
      do: send(s.owner, {:med_ex_rtc, s.ref, :closed})

    :ok
  end

  defp stop_pc(pc, completion) do
    monitor = Process.monitor(pc)
    # Keep the link until cleanup finishes, including initializer watchdog exit.
    if Process.alive?(pc), do: Process.exit(pc, :shutdown)

    result =
      receive do
        {:DOWN, ^monitor, :process, ^pc, _} -> :ok
      after
        @operation_ms ->
          Process.exit(pc, :kill)

          receive do
            {:DOWN, ^monitor, :process, ^pc, _} -> :ok
          after
            @operation_ms -> {:error, {:outcome_unknown, :rtc_close_failed}}
          end
      end

    if result == :ok, do: :atomics.put(completion, 1, 1)
    Process.demonitor(monitor, [:flush])
    result
  end

  defp observe_close(peer, monitor, deadline) do
    receive do
      {:DOWN, ^monitor, :process, pid, _} when pid == peer.pid ->
        if now() <= deadline and :atomics.get(peer.completion, 1) == 1,
          do: :ok,
          else: {:error, {:outcome_unknown, :rtc_close_failed}}
    after
      max(0, deadline - now()) ->
        if Process.alive?(peer.pid), do: retire(peer)
        {:error, {:outcome_unknown, :rtc_close_failed}}
    end
  end

  defp retire(peer) do
    Process.unlink(peer.pid)
    Process.exit(peer.pid, :kill)
  end

  @doc "Validate owner and bounded ICE configuration before opening a signaling listener or peer."
  def validate_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and option_keys?(Keyword.keys(opts)) and
         local_owner?(opts[:owner]) and lease_option?(opts) and
         ice_policy?(
           Keyword.get(opts, :ice_servers, []),
           Keyword.get(opts, :ice_transport_policy, :all)
         ),
       do: :ok,
       else: {:error, :invalid_owner_or_options}
  end

  def validate_options(_), do: {:error, :invalid_owner_or_options}

  defp option_keys?(keys) do
    length(keys) == length(Enum.uniq(keys)) and
      Enum.all?(keys, &(&1 in [:owner, :ice_servers, :ice_transport_policy, :lease_deadline]))
  end

  defp lease_option?(opts) do
    case Keyword.fetch(opts, :lease_deadline) do
      :error -> true
      {:ok, deadline} -> valid_lease?(deadline)
    end
  end

  defp valid_lease?(deadline) when is_integer(deadline), do: (deadline - now()) in 1..0xFFFFFFFF
  defp valid_lease?(_), do: false

  defp local_owner?(owner), do: is_pid(owner) and node(owner) == node() and Process.alive?(owner)

  defp ice_policy?(servers, policy)
       when is_list(servers) and length(servers) <= 8 and policy in [:all, :relay] do
    Enum.all?(servers, &ice_server?/1) and (policy == :all or Enum.any?(servers, &turn?/1))
  end

  defp ice_policy?(_, _), do: false

  defp ice_server?(server) when is_map(server) do
    urls = Map.get(server, :urls, Map.get(server, "urls"))
    urls = if is_binary(urls), do: [urls], else: urls

    Enum.all?(
      Map.keys(server),
      &(&1 in [:urls, :username, :credential, "urls", "username", "credential"])
    ) and
      length(Enum.map(Map.keys(server), &to_string/1) |> Enum.uniq()) == map_size(server) and
      is_list(urls) and length(urls) in 1..8 and Enum.all?(urls, &ice_url?/1) and
      Enum.all?(Map.drop(server, [:urls, "urls"]), &ice_credential?/1)
  end

  defp ice_server?(_), do: false

  defp ice_credential?({_, value}) do
    is_binary(value) and byte_size(value) <= 1024 and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp ice_url?(value) when is_binary(value) and byte_size(value) in 1..2048 do
    with true <- String.valid?(value),
         [scheme, address] <- String.split(value, ":", parts: 2),
         true <- scheme in ~w(stun stuns turn turns),
         {:ok,
          %URI{host: host, port: port, userinfo: nil, fragment: nil, path: path, query: query}} <-
           URI.new("https://" <> address) do
      is_binary(host) and byte_size(host) in 1..253 and port in 1..65_535 and
        path in [nil, ""] and query in [nil, "transport=udp", "transport=tcp"]
    else
      _ -> false
    end
  end

  defp ice_url?(_), do: false

  defp ice_server_options(server) do
    for key <- [:urls, :username, :credential],
        value = Map.get(server, key, Map.get(server, Atom.to_string(key))),
        not is_nil(value),
        into: %{},
        do: {key, value}
  end

  defp turn?(server) do
    urls = Map.get(server, :urls, Map.get(server, "urls")) |> List.wrap()
    Enum.any?(urls, &Regex.match?(~r/\Aturns?:/, &1))
  end

  defp offer(sdp) do
    valid =
      byte_size(sdp) in 1..@max_sdp and String.valid?(sdp) and not String.contains?(sdp, <<0>>) and
        length(Regex.scan(~r/^m=/m, sdp)) == 1 and Regex.match?(~r/^m=audio [1-9][0-9]* /m, sdp) and
        Regex.match?(~r/^a=recvonly\r?$/m, sdp) and
        not Regex.match?(~r/^a=(sendonly|sendrecv)\r?$/m, sdp) and
        Regex.match?(~r/^a=rtpmap:[0-9]+ opus\/48000\/2\r?$/mi, sdp)

    if valid, do: :ok, else: {:error, :invalid_offer}
  end

  defp valid_packet?(p, seq, tick),
    do:
      is_binary(p) and byte_size(p) in 1..1275 and
        is_integer(seq) and seq in 0..0xFFFFFFFFFFFFFFFF and is_integer(tick) and
        tick in 0..0xFFFFFFFFFFFFFFFF

  defp now, do: System.monotonic_time(:millisecond)
end
