# credo:disable-for-this-file Credo.Check.Warning.WrongTestFilename
# Explicit isolated VM: mix test test/characterization/lifecycle_faults.exs
# MED_EX_RTC_FAULT_SOURCE_ROOT may point to the pinned baseline checkout. The
# same external invariants run against it; a baseline violation is evidence.
Code.require_file("../support/source_barrier.exs", __DIR__)

defmodule MedEx.RTC.LifecycleFaults do
  use ExUnit.Case, async: false
  alias ExWebRTC.PeerConnection
  alias MedEx.RTC.{Provider, SourceBarrier}
  @root Path.expand("../../../..", __DIR__)
  @moduletag timeout: 30_000, capture_log: true

  test "failed negotiation at its original cutoff retains both physical stop stages" do
    {_receiver, offer} = receiver()
    {path, source} = source()
    remote = remote_call(source)
    stop = cleanup_call(source)

    wrapped_remote =
      "MedEx.RTC.SourceBarrier.before_call(:remote, {pc, initial.deadline}, fn -> #{remote} end)"

    wrapped_stop =
      "MedEx.RTC.SourceBarrier.before_call(:cleanup, {pc, initial.deadline}, fn -> #{stop} end)" <>
        if(String.ends_with?(stop, "\n"), do: "\n", else: "")

    SourceBarrier.with_source(path, [{remote, wrapped_remote}, {stop, wrapped_stop}], fn ->
      SourceBarrier.arm(:remote)
      {caller, caller_ref} = start_answer(offer)
      assert_receive {:rtc_barrier, provider, :remote, gate, {pc, cutoff}}, 2_000
      refs = media_monitors(provider, pc)
      :ok = :sys.suspend(pc)
      wait_until(cutoff - 150)
      SourceBarrier.arm(:cleanup, provider)
      send(provider, {:rtc_continue, gate})
      await_pc_call(pc, provider, cutoff + 100)
      wait_until(cutoff + 20)
      :ok = :sys.resume(pc)
      assert_receive {:rtc_barrier, ^provider, :cleanup, cleanup, {^pc, ^cutoff}}, 1_000

      wedge_pc(pc)
      cleanup_start = now()
      send(provider, {:rtc_continue, cleanup})
      assert_receive {:answer_result, ^caller, result, elapsed}, 3_000
      assert result == {:error, :negotiation_failed}
      assert now() - cleanup_start >= 1_000
      assert elapsed >= 10_000 and elapsed < 13_000
      observe_all(refs, 2_000)
      send(caller, :done)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}

      SourceBarrier.record("negotiation_cutoff_forced_stop", %{
        answer_ms: elapsed,
        cleanup_ms: now() - cleanup_start,
        provider_pc_and_transports_down: true
      })
    end)
  end

  test "a real synchronous dependency call stalled past initialization watchdog stays unknown" do
    {_receiver, offer} = receiver()
    {path, source} = source()
    remote = remote_call(source)

    wrapped =
      "MedEx.RTC.SourceBarrier.before_call(:remote, {pc, initial.deadline}, fn -> #{remote} end)"

    SourceBarrier.with_source(path, [{remote, wrapped}], fn ->
      SourceBarrier.arm(:remote)
      {caller, caller_ref} = start_answer(offer)
      assert_receive {:rtc_barrier, provider, :remote, gate, {pc, _cutoff}}, 2_000
      refs = media_monitors(provider, pc)
      :ok = :sys.suspend(pc)
      send(provider, {:rtc_continue, gate})
      await_pc_call(pc, provider, now() + 1_000)
      # The PC receives the actual GenServer call. Suspend its actual caller
      # while blocked, so its 5 s inner timeout cannot execute. This explicitly
      # models a descheduled initializer; it does not assert that ExWebRTC's
      # ordinary 5 s call timeout itself lasts 13 s.
      true = :erlang.suspend_process(provider)
      assert_receive {:answer_result, ^caller, result, elapsed}, 14_000
      assert result == {:error, {:outcome_unknown, :rtc_close_failed}}
      assert elapsed >= 13_000 and elapsed < 14_000
      observe_all(refs, 2_000)
      send(caller, :done)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}

      SourceBarrier.record("stalled_call_watchdog", %{
        answer_ms: elapsed,
        actual_dependency_call_enqueued: true,
        initializer_descheduled: true,
        provider_pc_and_transports_down: true
      })
    end)
  end

  test "missing the matching second-wait DOWN cannot become successful or repeatable close" do
    {_receiver, offer} = receiver()
    {path, _source} = source()
    needle = "Process.exit(pc, :kill)"
    wrapped = "MedEx.RTC.SourceBarrier.withhold_down(pc, monitor, Process.exit(pc, :kill))"

    SourceBarrier.with_source(path, [{needle, wrapped}], fn ->
      assert {:ok, peer, _answer} = Provider.answer(offer, owner: self(), ice_servers: [])
      pc = :sys.get_state(peer.pid).pc
      refs = media_monitors(peer.pid, pc)

      wedge_pc(pc)
      SourceBarrier.arm(:withhold_down, peer.pid)
      started = now()
      assert {:error, {:outcome_unknown, :rtc_close_failed}} = Provider.close(peer)
      peer_pid = peer.pid
      assert_receive {:rtc_down_withheld, ^peer_pid, ^pc, _}
      assert now() - started >= 2_000 and now() - started < 3_000
      observe_all(refs, 1_000)
      assert {:error, {:outcome_unknown, :rtc_close_failed}} = Provider.close(peer)
      expected_ref = Provider.peer_ref(peer)
      refute_receive {:med_ex_rtc, ^expected_ref, :closed}

      SourceBarrier.record("second_wait_without_down", %{
        elapsed_ms: now() - started,
        real_down_withheld_from_cleanup: true,
        repeat_unknown: true
      })
    end)
  end

  test "PC cleanup proof alone cannot return close before the Provider exits" do
    {_receiver, offer} = receiver()
    {path, source} = source()

    needle =
      if String.contains?(source, "result = stop_pc(s.pc, s.completion)"),
        do: "result = stop_pc(s.pc, s.completion)",
        else: "    stop_pc(s.pc)\n"

    replacement =
      needle <> "\n    MedEx.RTC.SourceBarrier.before_call(:pc_stopped, s.pc, fn -> :ok end)\n"

    SourceBarrier.with_source(path, [{needle, replacement}], fn ->
      parent = self()

      {owner, owner_ref} =
        spawn_monitor(fn ->
          {:ok, peer, _} = Provider.answer(offer, owner: self(), ice_servers: [])
          send(parent, {:owned_peer, self(), peer})

          receive do
            :close -> send(parent, {:closed_result, self(), Provider.close(peer)})
          end
        end)

      assert_receive {:owned_peer, ^owner, peer}, 12_000
      pc = :sys.get_state(peer.pid).pc
      refs = media_monitors(peer.pid, pc)
      SourceBarrier.arm(:pc_stopped, peer.pid)
      send(owner, :close)
      assert_receive {:rtc_barrier, provider, :pc_stopped, gate, ^pc}, 2_000
      refute Process.alive?(pc)
      if completion = Map.get(peer, :completion), do: assert(:atomics.get(completion, 1) == 1)
      assert Process.alive?(provider)
      refute_receive {:closed_result, ^owner, :ok}, 100
      send(provider, {:rtc_continue, gate})
      assert_receive {:closed_result, ^owner, :ok}, 2_000
      observe_all(refs, 1_000)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}
    end)
  end

  defp source do
    root = System.get_env("MED_EX_RTC_FAULT_SOURCE_ROOT", @root)
    path = Path.join(root, "extensions/med_ex_rtc/lib/med_ex/rtc/provider.ex")
    {path, File.read!(path)}
  end

  defp remote_call(source) do
    [call] =
      Regex.run(
        ~r/PeerConnection\.set_remote_description\(pc, %SessionDescription\{\s+type: :offer,\s+sdp: initial.offer\s+\}\)/,
        source
      )

    call
  end

  defp cleanup_call(source) do
    if String.contains?(source, "stop_pc(pc, initial.completion)"),
      do: "stop_pc(pc, initial.completion)",
      else: "        stop_pc(pc)\n"
  end

  defp start_answer(offer) do
    parent = self()

    spawn_monitor(fn ->
      started = now()
      result = Provider.answer(offer, owner: self(), ice_servers: [])
      send(parent, {:answer_result, self(), result, now() - started})

      receive do
        :done -> :ok
      end
    end)
  end

  defp media_monitors(provider, pc) do
    children = :sys.get_state(pc) |> Map.take([:ice_pid, :dtls_transport]) |> Map.values()
    assert length(children) == 2 and Enum.all?(children, &is_pid/1)
    refs = Enum.map([provider, pc | children], &{Process.monitor(&1), &1})

    on_exit(fn -> Enum.each([provider, pc | children], &kill_process/1) end)

    refs
  end

  defp kill_process(pid) do
    Process.unlink(pid)
    if Process.alive?(pid), do: Process.exit(pid, :kill)
  end

  defp observe_all(refs, timeout) do
    for {ref, pid} <- refs do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, timeout
      refute Process.alive?(pid)
    end
  end

  defp await_pc_call(pc, provider, deadline) do
    {:messages, messages} = Process.info(pc, :messages)

    call? =
      Enum.any?(messages, fn
        {:"$gen_call", {^provider, _}, {:set_remote_description, _}} -> true
        _ -> false
      end)

    unless call? do
      assert now() < deadline, "actual synchronous dependency call never reached PC"
      Process.sleep(1)
      await_pc_call(pc, provider, deadline)
    end
  end

  defp receiver do
    {:ok, pc} =
      PeerConnection.start_link(ice_servers: [], audio_codecs: [:opus], video_codecs: [])

    on_exit(fn -> if Process.alive?(pc), do: PeerConnection.stop(pc) end)
    {:ok, _} = PeerConnection.add_transceiver(pc, :audio, direction: :recvonly)
    {:ok, offer} = PeerConnection.create_offer(pc)
    :ok = PeerConnection.set_local_description(pc, offer)
    assert_receive {:ex_webrtc, ^pc, {:ice_gathering_state_change, :complete}}, 6_000
    {pc, PeerConnection.get_local_description(pc).sdp}
  end

  defp wedge_pc(pc) do
    blocker =
      spawn(fn ->
        :sys.replace_state(
          pc,
          fn state ->
            Process.flag(:trap_exit, true)

            receive do
              :unblock -> state
            end
          end,
          :infinity
        )
      end)

    on_exit(fn -> Process.exit(blocker, :kill) end)

    Enum.reduce_while(1..200, :ok, fn _, _ ->
      case Process.info(pc, [:trap_exit, :current_function]) do
        [{:trap_exit, true}, {:current_function, {__MODULE__, _, _}}] ->
          {:halt, :ok}

        _ ->
          Process.sleep(5)
          {:cont, :ok}
      end
    end)
  end

  defp wait_until(deadline) do
    remaining = deadline - now()
    if remaining > 0, do: Process.sleep(remaining)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
