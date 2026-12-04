defmodule MedEx.Qualification.FileCalls do
  @moduledoc false
  @functions [
    open: 2,
    close: 1,
    read: 2,
    pread: 3,
    write: 2,
    pwrite: 3,
    sync: 1,
    datasync: 1,
    make_link: 2,
    read_file: 1
  ]

  def start do
    pid = spawn(fn -> loop(%{fds: %{}, pending: %{}, counts: %{}, root: nil}) end)

    for {name, arity} <- @functions do
      :erlang.trace_pattern({:file, name, arity}, [{:_, [], [{:return_trace}]}], [:local])
    end

    :erlang.trace(:all, true, [:call, :set_on_spawn, {:tracer, pid}])
    pid
  end

  def phase(pid, ancestor) do
    barrier()
    call(pid, {:phase, ancestor})
  end

  def counts(pid) do
    barrier()
    call(pid, :counts)
  end

  def stop(pid) do
    :erlang.trace(:all, false, [:call, :set_on_spawn])

    for {name, arity} <- @functions,
        do: :erlang.trace_pattern({:file, name, arity}, false, [:local])

    send(pid, :stop)
  end

  defp barrier do
    reference = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^reference} -> :ok
    end
  end

  defp call(pid, operation) do
    ref = make_ref()
    send(pid, {self(), ref, operation})

    receive do
      {^ref, reply} -> reply
    after
      30_000 -> raise "File-operation collector did not drain"
    end
  end

  defp loop(state) do
    receive do
      {:trace, pid, :call, {:file, operation, args}} ->
        stack = Map.get(state.pending, pid, [])
        loop(%{state | pending: Map.put(state.pending, pid, [{operation, args} | stack])})

      {:trace, pid, :return_from, {:file, operation, _}, result} ->
        case Map.get(state.pending, pid, []) do
          [{^operation, args} | rest] ->
            state = %{state | pending: Map.put(state.pending, pid, rest)}
            loop(record(state, operation, args, result))

          _ ->
            loop(state)
        end

      {caller, ref, {:phase, root}} ->
        send(caller, {ref, :ok})
        loop(%{state | root: root, counts: %{}})

      {caller, ref, :counts} ->
        send(caller, {ref, state.counts})
        loop(state)

      :stop ->
        :ok
    end
  end

  defp record(state, :open, [path, _], {:ok, fd}) do
    %{state | fds: Map.put(state.fds, fd, to_string(path))}
  end

  defp record(state, :close, [fd], _), do: %{state | fds: Map.delete(state.fds, fd)}

  defp record(state, operation, args, result) do
    path =
      case operation do
        :read_file -> to_string(hd(args))
        :make_link -> to_string(hd(args))
        _ -> Map.get(state.fds, hd(args), "unattributed")
      end

    historical = is_binary(state.root) and String.starts_with?(path, state.root <> "/")
    name = Atom.to_string(operation)

    bytes = operation_bytes(operation, args, result)

    counter =
      Map.get(state.counts, name, %{
        calls: 0,
        bytes: 0,
        historical_calls: 0,
        historical_bytes: 0,
        unattributed_calls: 0
      })

    counter = %{
      counter
      | calls: counter.calls + 1,
        bytes: counter.bytes + bytes,
        historical_calls: counter.historical_calls + if(historical, do: 1, else: 0),
        historical_bytes: counter.historical_bytes + if(historical, do: bytes, else: 0),
        unattributed_calls:
          counter.unattributed_calls + if(path == "unattributed", do: 1, else: 0)
    }

    %{state | counts: Map.put(state.counts, name, counter)}
  end
end

defmodule MedEx.Qualification.ReconnectWorker do
  @moduledoc false
  alias MedEx.Qualification.FileCalls
  alias MedEx.{Receipt, StreamWriter}
  alias MedEx.Storage.File, as: Storage
  @frames 12

  def run(checkout, evidence, counts) do
    Code.require_file(Path.join(checkout, "core/med_capture/test/support/fixture_helper.exs"))
    {:ok, _} = Application.ensure_all_started(:crypto)
    {revision, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: checkout)
    File.write!(Path.join(evidence, "source-revision"), revision)
    Code.ensure_loaded!(StreamWriter)
    warm_api = function_exported?(StreamWriter, :retire_with_prefix, 3)
    results = Enum.map(counts, &history(evidence, &1, warm_api))
    objective = Enum.all?(results, & &1.warm.zero_historical_work)

    report = %{
      schema: "medex.reconnect_benchmark.v1",
      source_revision: String.trim(revision),
      checkout: checkout,
      groups: counts,
      frames_per_group: @frames,
      samples_per_frame: 960,
      unconfirmed_groups: 1,
      warm_handoff_api: warm_api,
      objective_passed: objective,
      measurement: "BEAM file API calls and returned bytes; kernel tracing is a separate fixture",
      fixture_sha256: sha(File.read!(__ENV__.file)),
      histories: results
    }

    File.write!(Path.join(evidence, "reconnect.json"), [JSON.encode_to_iodata!(report), "\n"], [
      :sync
    ])

    if warm_api and not objective, do: raise("Warm reconnect touched confirmed historical data")
  end

  defp operation_bytes(operation, args, result) do
    case {operation, result} do
      {read, {:ok, value}} when read in [:read, :pread, :read_file] and is_binary(value) ->
        byte_size(value)

      {write, :ok} when write in [:write, :pwrite] ->
        IO.iodata_length(List.last(args))

      _ ->
        0
    end
  end

  defp history(evidence, count, warm_api) do
    root = Path.join(evidence, "capture-#{count}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    {:ok, owner} = MedEx.TestRootOwner.start(root)
    spec = MedEx.CaptureFixture.spec()
    directory = Path.join(root, "f1")
    trace = FileCalls.start()
    {:ok, writer} = StreamWriter.start_link(options(spec, directory, "f1", owner))
    FileCalls.phase(trace, directory)
    {:ok, initial} = StreamWriter.receipt(writer, "f1", 5_000)

    {last, known, latencies, peaks} =
      Enum.reduce(0..(count - 1), {initial, initial, [], %{}}, fn group,
                                                                  {last, _, times, peaks} ->
        for n <- 0..(@frames - 1) do
          seq = group * @frames + n
          {:ok, _} = StreamWriter.push(writer, "f1", MedEx.CaptureFixture.frame(seq), 10_000)
        end

        {us, {:ok, receipt}} =
          :timer.tc(fn -> StreamWriter.checkpoint(writer, "f1", effect()) end)

        current = resources(%{writer: writer, observer: trace})
        {receipt, last, [us | times], merge_peaks(peaks, current)}
      end)

    production = %{
      durable_ack_us: distribution(latencies),
      operations: FileCalls.counts(trace),
      process_peaks: peaks,
      resource_observations: count
    }

    FileCalls.phase(trace, directory)

    {retire_us, prefix} =
      :timer.tc(fn ->
        if warm_api do
          {:ok, prefix} =
            Function.capture(StreamWriter, :retire_with_prefix, 3).(writer, "f1", 300_000)

          prefix
        else
          :ok = StreamWriter.retire(writer, "f1", 300_000)

          {:ok, prefix} =
            Storage.recover(directory,
              stream: spec,
              fence: "f1",
              root_owner: owner,
              known_receipt: last,
              timeout: 300_000
            )

          prefix
        end
      end)

    retire_operations = FileCalls.counts(trace)
    warm = reconnect(trace, directory, {root, spec, owner}, prefix, known, count, warm_api)

    warm = %{
      warm
      | zero_historical_work:
          warm.zero_historical_work and
            historical_free?(retire_operations)
    }

    FileCalls.phase(trace, directory)

    {cold_us, {:ok, recovered}} =
      :timer.tc(fn ->
        Storage.recover(directory,
          stream: spec,
          fence: "f1",
          root_owner: owner,
          known_receipt: last,
          timeout: 300_000
        )
      end)

    true = Receipt.exact_prefix?(recovered.receipt, last)

    cold = %{
      cache_state: "fresh parser; host page cache retained",
      validation_us: cold_us,
      operations: FileCalls.counts(trace)
    }

    FileCalls.stop(trace)
    :ok = GenServer.stop(owner)

    %{
      groups: count,
      logical_bytes: count * @frames * 1920,
      retire_us: retire_us,
      production: production,
      retire_operations: retire_operations,
      warm: warm,
      cold: cold
    }
  end

  defp reconnect(trace, directory, {root, spec, owner}, prefix, known, count, warm_api) do
    FileCalls.phase(trace, directory)
    opts = [stream: spec, fence: "f1", root_owner: owner, known_receipt: known, timeout: 300_000]
    opts = if warm_api, do: Keyword.put(opts, :verified_prefix, prefix), else: opts
    {confirm_us, {:ok, prefix}} = :timer.tc(fn -> Storage.confirm_prefix(directory, opts) end)
    confirm_operations = FileCalls.counts(trace)
    FileCalls.phase(trace, directory)
    target = Path.join(root, "f2")
    opts = options(spec, target, "f2", owner) |> Keyword.put(:predecessor, prefix)

    {prepare_us, {:ok, prepared}} =
      :timer.tc(fn ->
        Storage.prepare_successor(target, Keyword.put(opts, :timeout, 300_000))
      end)

    prepare_operations = FileCalls.counts(trace)
    FileCalls.phase(trace, directory)

    {open_us, {:ok, next}} =
      :timer.tc(fn ->
        StreamWriter.start_link(Keyword.put(opts, :predecessor, prepared))
      end)

    open_operations = FileCalls.counts(trace)
    FileCalls.phase(trace, directory)
    {:ok, _} = StreamWriter.push(next, "f2", MedEx.CaptureFixture.frame(count * @frames), 10_000)
    {first_ack_us, {:ok, _}} = :timer.tc(fn -> StreamWriter.checkpoint(next, "f2", effect()) end)
    first_ack_operations = FileCalls.counts(trace)
    process_snapshot = resources(%{writer: next, observer: trace})
    :ok = StreamWriter.retire(next, "f2", 300_000)

    operations = %{
      confirmation: confirm_operations,
      preparation: prepare_operations,
      successor_open: open_operations,
      first_ack: first_ack_operations
    }

    zero = operations |> Map.values() |> Enum.all?(&historical_free?/1)

    %{
      confirm_us: confirm_us,
      prepare_us: prepare_us,
      successor_open_us: open_us,
      replay_to_first_ack_us: confirm_us + prepare_us + open_us + first_ack_us,
      first_ack_us: first_ack_us,
      operations: operations,
      zero_historical_work: zero,
      process_snapshot: process_snapshot
    }
  end

  defp resources(processes) do
    for {role, pid} <- processes, into: %{} do
      values = Process.info(pid, [:memory, :message_queue_len, :total_heap_size]) || []
      {role, Map.new(values)}
    end
  end

  defp merge_peaks(previous, current) do
    Map.merge(previous, current, fn _role, old, new ->
      Map.merge(old, new, fn _metric, left, right -> max(left, right) end)
    end)
  end

  defp historical_free?(operations) do
    Enum.all?(~w(make_link sync datasync read pread read_file), fn name ->
      get_in(operations, [name, :historical_calls]) in [nil, 0] and
        get_in(operations, [name, :unattributed_calls]) in [nil, 0]
    end)
  end

  defp options(spec, directory, fence, owner) do
    [
      owner: self(),
      stream: spec,
      fence: fence,
      artifact_dir: directory,
      root_owner: owner,
      admit_by: System.monotonic_time(:millisecond) + 300_000,
      wait_until: System.monotonic_time(:millisecond) + 300_000,
      limits: %{}
    ]
  end

  defp effect do
    deadline = System.monotonic_time(:millisecond) + 300_000
    %{admit_by: deadline, wait_until: deadline}
  end

  defp distribution(times) do
    sorted = Enum.sort(times)
    at = fn n -> Enum.at(sorted, max(0, div(length(sorted) * n + 99, 100) - 1)) end
    %{count: length(times), p50: at.(50), p95: at.(95), p99: at.(99), max: List.last(sorted)}
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end

[checkout, evidence, groups] = Enum.reject(System.argv(), &(&1 == "--"))

MedEx.Qualification.ReconnectWorker.run(
  checkout,
  evidence,
  groups |> String.split(",") |> Enum.map(&String.to_integer/1)
)
