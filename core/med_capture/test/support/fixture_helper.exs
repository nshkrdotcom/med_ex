defmodule MedEx.TestRootOwner do
  use GenServer
  def start(root), do: GenServer.start(__MODULE__, root)

  def init(root) do
    Process.flag(:trap_exit, true)
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    executable =
      System.find_executable("flock") || raise "Linux flock is required for storage conformance"

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        {:line, 1024},
        args: [
          "--no-fork",
          "--exclusive",
          "--nonblock",
          Path.join(root, ".root.lock"),
          "sh",
          "-c",
          "printf 'locked\\n'; exec cat >/dev/null"
        ]
      ])

    receive do
      {^port, {:data, {:eol, "locked"}}} -> {:ok, %{root: root, port: port, token: make_ref()}}
      {^port, {:exit_status, _}} -> {:stop, :root_in_use}
    after
      2_000 ->
        Port.close(port)
        {:stop, :root_lock_timeout}
    end
  end

  def handle_call({operation, path}, _, state)
      when operation == :med_ex_root_ownership do
    if Port.info(state.port) != nil and
         (path == state.root or String.starts_with?(path, state.root <> "/")),
       do: {:reply, {:ok, Map.take(state, [:root, :token])}, state},
       else: {:reply, {:error, :unowned_path}, state}
  end

  def handle_call(
        {:med_ex_begin_consumer, path, {epoch, _} = scope, mode, _parent},
        {pid, _},
        state
      )
      when mode in [:read, :write] do
    if epoch == state.token and
         (path == state.root or String.starts_with?(path, state.root <> "/")) do
      scopes = Map.put(Map.get(state, :scopes, %{}), scope, {pid, Process.monitor(pid)})
      {:reply, :ok, Map.put(state, :scopes, scopes)}
    else
      {:reply, {:error, :unowned_path}, state}
    end
  end

  def handle_call({:med_ex_finish_consumer, scope, _}, {pid, _}, state) do
    case Map.get(Map.get(state, :scopes, %{}), scope) do
      {^pid, ref} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, Map.put(state, :scopes, Map.delete(state.scopes, scope))}

      _ ->
        {:reply, {:error, :unowned_scope}, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    # The fixture must not silently pass a leaked scope.
    if Enum.any?(Map.get(state, :scopes, %{}), fn {_, v} -> v == {pid, ref} end),
      do: {:stop, {:unretired_scope, reason}, state},
      else: {:noreply, state}
  end

  def handle_info({port, {:exit_status, _}}, %{port: port} = state), do: {:stop, :normal, state}
  def handle_info({:EXIT, port, _}, %{port: port} = state), do: {:stop, :normal, state}
  def handle_info(_, state), do: {:noreply, state}

  def terminate(_, state) do
    os_pid =
      case Port.info(state.port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    if Port.info(state.port), do: Port.close(state.port)
    if os_pid, do: await_os_exit(os_pid, 250)
    :ok
  end

  defp await_os_exit(pid, attempts) do
    cond do
      not File.exists?("/proc/#{pid}") ->
        :ok

      attempts == 0 ->
        raise "root helper OS process did not exit"

      true ->
        Process.sleep(2)
        await_os_exit(pid, attempts - 1)
    end
  end
end

defmodule MedEx.CaptureFixture do
  alias MedEx.{SampleFrame, Serialization, StreamSpec, StreamWriter}
  alias MedEx.Storage.File, as: Store

  def root do
    suffix = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    root = Path.join(System.tmp_dir!(), "med_ex_artifacts_" <> suffix)
    File.mkdir!(root)
    {:ok, owner} = MedEx.TestRootOwner.start(root)
    %{root: root, root_owner: owner, dir: Path.join(root, "f1"), spec: spec()}
  end

  def cleanup(fixture) do
    if Process.alive?(fixture.root_owner) do
      await_scopes(fixture.root_owner, 500)
      GenServer.stop(fixture.root_owner)
    end

    File.rm_rf!(fixture.root)
  end

  defp await_scopes(owner, remaining) do
    unless map_size(Map.get(:sys.get_state(owner), :scopes, %{})) == 0 do
      if remaining == 0, do: raise("test writer did not retire its scope")
      Process.sleep(2)
      await_scopes(owner, remaining - 1)
    end
  end

  def spec do
    spec = %StreamSpec{
      acquisition_id: "acquisition",
      source_ref: "source",
      boot_id: "boot",
      stream_id: "audio",
      source_epoch: 0,
      descriptor_ref: String.duplicate("0", 64),
      modality: "medex:audio",
      encoding: :s16le,
      sample_rate: {48_000, 1},
      channels: [%{id: "mono", label: "Mono", unit: :unknown, calibration: :unknown}],
      capabilities: %{
        encodings: [:s16le],
        max_frame_samples: 960,
        max_payload_bytes: 1920,
        commands: [],
        replay: :durable_spool
      }
    }

    %{spec | descriptor_ref: Serialization.descriptor_ref(spec)}
  end

  def frame(sequence, sample \\ nil, config \\ 0) do
    spec = spec()

    %SampleFrame{
      stream_id: spec.stream_id,
      source_epoch: spec.source_epoch,
      descriptor_ref: spec.descriptor_ref,
      sequence: sequence,
      first_sample: sample || sequence * 960,
      sample_count: 960,
      config_epoch: config,
      payload: :binary.copy(<<rem(sequence, 256), 0>>, 960)
    }
  end

  def opts(f, extra \\ []),
    do:
      Keyword.merge(
        [
          owner: self(),
          stream: f.spec,
          fence: "f1",
          artifact_dir: f.dir,
          root_owner: f.root_owner,
          admit_by: System.monotonic_time(:millisecond) + 5_000,
          wait_until: System.monotonic_time(:millisecond) + 10_000,
          limits: %{}
        ],
        extra
      )

  def start(f, extra \\ []),
    do:
      StreamWriter.start_link_internal(
        opts(f, extra),
        Process.get({StreamWriter, :test_storage}, Store),
        Process.get({StreamWriter, :fault_hook})
      )

  def effect(timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    %{admit_by: deadline, wait_until: deadline}
  end

  def finish_and_verify(writer, fixture, fence \\ "f1") do
    {:ok, _} = StreamWriter.checkpoint(writer, fence, effect())
    {:ok, closed} = StreamWriter.finish(writer, fence, effect())

    {:ok, recovered} =
      Store.reconcile_terminal(fixture.dir,
        stream: fixture.spec,
        fence: fence,
        root_owner: fixture.root_owner,
        known_receipt: closed.receipt
      )

    %{receipt: closed.receipt, index: recovered.index, recovered: recovered}
  end

  def recover(f, extra \\ []) do
    options = Keyword.merge([stream: f.spec, fence: "f1", root_owner: f.root_owner], extra)

    case Process.get({Store, :recovery_hook}) do
      nil -> Store.recover(f.dir, options)
      hook -> Store.recover_internal(f.dir, options, hook)
    end
  end

  def expected(prefix) do
    %{
      root_owner: prefix.provenance.root_owner,
      index_digest: prefix.index_digest,
      stream_id: prefix.stream.stream_id,
      source_epoch: prefix.stream.source_epoch,
      descriptor_ref: prefix.stream.descriptor_ref,
      fence: prefix.fence,
      journal_id: prefix.receipt.journal_id
    }
  end

  def verified(prefix) do
    Store.read_verified_index(
      prefix.artifact_dir,
      prefix.index_digest,
      expected(prefix),
      MedEx.RecordingLimits.maximum().index_bytes
    )
  end

  def retire(pid, fence \\ "f1") do
    monitor = Process.monitor(pid)
    if Process.alive?(pid), do: StreamWriter.retire(pid, fence, 2_000)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _} -> :ok
    after
      2_000 -> raise "writer did not retire"
    end
  end
end
