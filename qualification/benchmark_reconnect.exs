# Runs this same driver against either checkout. Storage is supplied exclusively
# by the target; this script contains no reader for any physical layout.
defmodule MedEx.Qualification.ReconnectDriver do
  @moduledoc false

  def main(args) do
    {opts, [], []} =
      OptionParser.parse(args, strict: [checkout: :string, evidence: :string, groups: :string])

    checkout = opts |> Keyword.fetch!(:checkout) |> Path.expand()
    evidence = opts |> Keyword.fetch!(:evidence) |> Path.expand()
    revision = prepare_target!(checkout, evidence)
    groups = opts[:groups] || "1671,7300"
    counts = groups |> String.split(",") |> Enum.map(&String.to_integer/1)

    unless counts != [] and Enum.all?(counts, &(&1 in 2..7300)),
      do: raise("Groups must be 2..7300")

    env = [
      {"MIX_ENV", "test"},
      {"MIX_BUILD_PATH", Path.join(evidence, "build")},
      {"MIX_DEPS_PATH", Path.join(evidence, "deps")},
      {"MIX_LOCKFILE", Path.join(checkout, "mix.lock")},
      {"MIX_EXS", nil},
      {"MIX_BUILD_ROOT", nil}
    ]

    worker = Path.join(__DIR__, "benchmark_reconnect_worker.exs")
    supervisor = Path.expand("../build_support/qualification_process.py", __DIR__)

    identities =
      for path <-
            [__ENV__.file, worker, supervisor] ++
              Enum.map(~w(mix.lock .tool-versions), &Path.join(checkout, &1)),
          into: %{},
          do: {path, sha(path)}

    write!(Path.join(evidence, "inputs.json"), %{
      target: checkout,
      target_revision: revision,
      files: identities,
      groups: counts,
      elixir: System.version(),
      otp: :erlang.system_info(:otp_release) |> to_string(),
      build: Map.new(env)
    })

    command!(checkout, evidence, "dependencies", ["deps.get", "--check-locked"], env)
    command!(checkout, evidence, "compile", ["compile", "--warnings-as-errors"], env)

    command!(
      checkout,
      evidence,
      "benchmark",
      ["run", "--no-start", worker, "--", checkout, evidence, groups],
      env
    )

    unless clean_revision!(checkout) == revision and
             Enum.all?(identities, fn {path, digest} -> sha(path) == digest end),
           do: raise("Benchmark source, helper or lock changed during the run")

    IO.puts("Reconnect evidence: " <> Path.join(evidence, "reconnect.json"))
  end

  defp prepare_target!(checkout, evidence) do
    unless File.regular?(Path.join(checkout, "mix.exs")), do: raise("Missing target checkout")
    revision = clean_revision!(checkout)
    if File.exists?(evidence), do: raise("Benchmark evidence must be new")

    if String.starts_with?(evidence <> "/", checkout <> "/"),
      do: raise("Evidence must be outside the target checkout")

    File.mkdir_p!(Path.dirname(evidence))
    File.mkdir!(evidence)
    File.chmod!(evidence, 0o700)
    revision
  end

  defp command!(checkout, evidence, name, args, env) do
    log = Path.join(evidence, name <> ".log")
    metadata = Path.join(evidence, name <> ".command.json")
    started = System.monotonic_time(:millisecond)

    command = %{
      cwd: checkout,
      argv: ["mix" | args],
      status: "incomplete",
      cleanup: "unknown",
      started_monotonic_ms: started,
      wall_time_limit_seconds: 5400
    }

    write!(metadata, command)
    mix = System.find_executable("mix") || raise("Missing Mix; see #{metadata}")
    python = System.find_executable("python3") || raise("Missing Python; see #{metadata}")
    supervisor = Path.expand("../build_support/qualification_process.py", __DIR__)

    port =
      Port.open({:spawn_executable, python}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: checkout,
        args: [supervisor, "--log", log, "5400", mix | args],
        env:
          Enum.map(env, fn {key, value} ->
            {String.to_charlist(key),
             if(is_nil(value), do: false, else: String.to_charlist(value))}
          end)
      ])

    code = File.open!(log <> ".supervisor", [:write], &wait(port, &1, name))

    result =
      Map.merge(command, %{
        status: if(code == 0, do: "passed", else: "failed"),
        exit_status: code,
        cleanup: if(code == 125, do: "unknown", else: "complete"),
        duration_ms: System.monotonic_time(:millisecond) - started
      })

    write!(Path.join(evidence, name <> ".result.json"), result)
    if code != 0, do: raise("#{name} exited #{code}; original output: #{log}")
  end

  defp wait(port, output, name) do
    receive do
      {^port, {:data, bytes}} ->
        IO.binwrite(output, bytes)
        wait(port, output, name)

      {^port, {:exit_status, code}} ->
        code
    after
      60_000 ->
        IO.puts("Benchmark #{name} is still running; private output is being retained")
        wait(port, output, name)
    end
  end

  defp clean_revision!(checkout) do
    {status, 0} = System.cmd("git", ["status", "--porcelain"], cd: checkout)
    unless String.trim(status) == "", do: raise("Benchmark target must be clean and committed")
    {revision, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: checkout)
    String.trim(revision)
  end

  defp write!(path, value),
    do: File.write!(path, [JSON.encode_to_iodata!(value), "\n"], [:exclusive, :sync])

  defp sha(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
end

MedEx.Qualification.ReconnectDriver.main(System.argv())
