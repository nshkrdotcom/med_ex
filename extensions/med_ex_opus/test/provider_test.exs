defmodule MedEx.Opus.ProviderTest do
  use ExUnit.Case, async: false
  alias MedEx.Opus.Provider
  @moduletag :tmp_dir
  defp pcm,
    do: for(i <- 0..959, into: <<>>, do: <<round(12_000 * :math.sin(i / 20))::little-signed-16>>)

  test "supported concrete exports and dependency closure remain independent" do
    internal =
      GenServer.behaviour_info(:callbacks) ++
        [child_spec: 1, module_info: 0, module_info: 1, __info__: 1]

    assert Enum.sort(Provider.__info__(:functions) -- internal) ==
             Enum.sort(start_link: 1, offer: 4, stop: 1)

    config = Mix.Project.config()

    deps =
      if config[:app] == :med_ex_opus do
        config[:deps]
      else
        path = Map.fetch!(Mix.Project.deps_paths(), :med_ex_opus)
        Mix.Project.in_project(:med_ex_opus, path, fn _ -> Mix.Project.config()[:deps] end)
      end

    deps = Enum.map(deps, &elem(&1, 0))
    refute :med_ex in deps
    refute :med_ex_rtc in deps
  end

  test "concrete owner API encodes one pinned-libopus packet and denies unrelated callers" do
    assert {:error, :invalid_owner_or_options} =
             Provider.start_link(owner: self(), format: :other)

    assert {:ok, pid} = Provider.start_link(owner: self())

    assert {:error, :not_owner} =
             Task.async(fn -> Provider.offer(pid, 1, 0, pcm()) end) |> Task.await()

    assert {:error, :not_owner} = Task.async(fn -> Provider.stop(pid) end) |> Task.await()
    assert {:error, :invalid_frame} = Provider.offer(pid, 1, 0, <<1>>)
    assert {:error, :invalid_frame} = Provider.offer(pid, :unbounded_atom, 0, pcm())
    assert :ok = Provider.offer(pid, 1, 9_007_199_254_740_993, pcm())
    assert_receive {:med_ex_encoded, 1, 9_007_199_254_740_993, packet}, 2000
    assert byte_size(packet) in 1..1275
    assert :ok = Provider.stop(pid)
    assert :ok = Provider.stop(pid)
  end

  test "real pinned decoder verifies non-silent 960-sample signal", %{tmp_dir: dir} do
    decoder = Path.join(dir, "decode")
    project = Mix.Project.deps_paths()[:med_ex_opus] || File.cwd!()
    app = to_string(:code.lib_dir(:med_ex_opus))

    {log, status} =
      System.cmd(
        "make",
        [
          "-C",
          project,
          "test-decoder",
          "MIX_APP_PATH=#{app}",
          "DECODER=#{decoder}",
          "DECODER_SRC=#{Path.join(__DIR__, "decode.c")}"
        ],
        stderr_to_stdout: true
      )

    assert status == 0, log
    {:ok, pid} = Provider.start_link(owner: self())
    assert :ok = Provider.offer(pid, 1, 0, pcm())
    assert_receive {:med_ex_encoded, 1, 0, packet}, 2000
    file = Path.join(dir, "packet")
    File.write!(file, packet)
    assert {"", 0} = System.cmd(decoder, [file])
    assert :ok = Provider.stop(pid)
  end

  test "real stalled encoder remains single-flight and its guardian retires the child" do
    assert :os.type() == {:unix, :linux}
    {:ok, provider} = Provider.start_link(owner: self())
    port = :sys.get_state(provider).port
    {:os_pid, guardian} = Port.info(port, :os_pid)
    children = "/proc/#{guardian}/task/#{guardian}/children"
    [worker] = File.read!(children) |> String.split() |> Enum.map(&String.to_integer/1)
    assert {_, 0} = System.cmd("kill", ["-STOP", "--", to_string(worker)])
    monitor = Process.monitor(provider)

    try do
      assert :ok = Provider.offer(provider, 1, 0, pcm())
      assert {:error, :busy} = Provider.offer(provider, 2, 960, pcm())
      assert_receive {:med_ex_encode_failed, 1, :encode_timeout}, 2_000
      assert_receive {:DOWN, ^monitor, :process, ^provider, :normal}, 1_000
      assert Port.info(port) == nil
      refute_receive {:med_ex_encoded, 1, _, _}
      # Guardian completion is checked independently of Provider DOWN.
      deadline = System.monotonic_time(:millisecond) + 2_000
      await_native_exit(worker, deadline)
      IO.puts("OPUS_REAL_STALL single_flight=true submit=accepted busy_port_reached=false")
    after
      if Process.alive?(provider), do: Provider.stop(provider)

      if File.exists?("/proc/#{worker}"),
        do: System.cmd("kill", ["-CONT", "--", to_string(worker)])
    end
  end

  test "hard-killing the BEAM reaps both the opus guardian and a stopped codec child" do
    assert :os.type() == {:unix, :linux}
    ebin = Path.dirname(:code.which(Provider))
    pid_file = Path.join(System.tmp_dir!(), "opus-kill-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(pid_file) end)

    code = """
    {:ok, provider} = MedEx.Opus.Provider.start_link(owner: self())
    port = :sys.get_state(provider).port
    {:os_pid, guardian} = Port.info(port, :os_pid)
    [worker] = "/proc/\#{guardian}/task/\#{guardian}/children" |> File.read!() |> String.split() |> Enum.map(&String.to_integer/1)
    {_, 0} = System.cmd("kill", ["-STOP", "--", to_string(worker)])
    File.write!(#{inspect(pid_file)}, "\#{guardian} \#{worker}")
    receive do :never -> :ok end
    """

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-pa", ebin, "-e", code]
      ])

    {:os_pid, beam_pid} = Port.info(port, :os_pid)
    deadline = System.monotonic_time(:millisecond) + 5_000

    {guardian, worker} =
      Stream.repeatedly(fn ->
        if File.exists?(pid_file) do
          case String.split(File.read!(pid_file)) do
            [g, w] -> {String.to_integer(g), String.to_integer(w)}
            _ -> nil
          end
        else
          nil
        end
      end)
      |> Enum.find(fn
        nil ->
          assert System.monotonic_time(:millisecond) < deadline
          Process.sleep(20)
          false

        _ ->
          true
      end)

    try do
      assert {_, 0} = System.cmd("kill", ["-KILL", "--", to_string(beam_pid)])
      assert_receive {^port, {:exit_status, _}}, 3_000
      reap_deadline = System.monotonic_time(:millisecond) + 3_000
      await_native_exit(guardian, reap_deadline)
      await_native_exit(worker, reap_deadline)
    after
      if Port.info(port) != nil, do: Port.close(port)

      for p <- [worker, guardian] do
        if File.exists?("/proc/#{p}"), do: System.cmd("kill", ["-KILL", "--", to_string(p)])
      end
    end
  end

  defp await_native_exit(pid, deadline) do
    if File.exists?("/proc/#{pid}") do
      assert System.monotonic_time(:millisecond) < deadline, "native worker survived retirement"

      receive do
      after
        10 -> await_native_exit(pid, deadline)
      end
    end
  end

  test "owner death closes the one provider Port", %{tmp_dir: _} do
    test = self()

    owner =
      spawn(fn ->
        {:ok, pid} = Provider.start_link(owner: self())
        send(test, {:provider, pid, :sys.get_state(pid).port})

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:provider, pid, port}, 6000
    monitor = Process.monitor(pid)
    send(owner, :done)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 2000
    assert Port.info(port) == nil
  end
end
