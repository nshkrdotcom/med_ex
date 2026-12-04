Code.require_file("qualification_scope.exs", __DIR__)
Code.require_file("ecosystem_graph.exs", __DIR__)
Code.require_file("qualification_sources.exs", __DIR__)
Code.require_file("release_inputs.exs", __DIR__)

defmodule MedEx.Build.EcosystemQC do
  @moduledoc false
  alias MedEx.Build.EcosystemGraph, as: Graph
  alias MedEx.Build.QualificationReceipt, as: Receipt
  alias MedEx.Build.QualificationScope, as: Scope
  alias MedEx.Build.QualificationSources, as: Sources
  alias MedEx.Build.ReleaseInputs

  @default_root Path.expand("../..", __DIR__)
  @switches [
    repos: :string,
    evidence: :string,
    base: :string,
    jobs: :integer,
    gate: :string,
    strict: :boolean,
    no_cache: :boolean,
    keep_failure: :boolean,
    volume: :string,
    enospc_root: :string,
    artifacts: :string,
    package: :string,
    all: :boolean,
    preflight: :boolean,
    turnserver: :string,
    expectations: :string,
    released: :string
  ]
  @usage """
  Usage: build_support/qualify_ecosystem.sh plan|dev|fast|full|resume|status [options]
         build_support/qualify_ecosystem.sh release (--package NAME | --all)
           --evidence NEW_DIRECTORY [--preflight] [--turnserver ABSOLUTE]
           [--artifacts MANIFEST --expectations EXPECTATIONS] [--released MANIFEST]
         build_support/qualify_ecosystem.sh verify-proof --evidence SDK_EVIDENCE
           --artifacts CONSUMING_MANIFEST --expectations CONSUMING_EXPECTATIONS
  SDK release --all selects only the three SDK packages. Retained Opus 0.4.0
  requires its original archive, genuine lock and independently trusted source
  evidence; pass --released and --expectations. No release gate rebuilds that
  unchanged identity. See guides/releasing.md for provisioning and provenance.
    --repos DIR      Parent directory of med_ex and med_fabric
    --base REV       Change base for plan/dev (default HEAD in each repo)
    --evidence DIR   Private receipt directory, required for resume/status
    --gate ID        Execute a single gate and its prerequisites
    --jobs N         Max concurrent MedEx cells, 1–4 (default 2)
    --strict         Run the exhaustive MedEx matrix
    --no-cache       Re-execute selected gates
    --keep-failure   Retain private intermediate diagnostics where supported
    --volume DIR     Existing disposable ext4 volume for both 1740-second soaks
    --enospc-root DIR Dedicated marked ext4 loop mount for physical SDK ENOSPC
    --artifacts FILE Exact selected manifest (six packages for integrated full)
    --expectations FILE Independently resolved package origins and source proof
  Bootstrap genuine dependencies once before fast/full: mix setup in each repo.
  Fast runs ordinary mix test in both repositories, with separate test receipts.
  Dev runs source tests for changed repositories (SDK changes also test Fabric).
  Neither mode builds consumer projections or satisfies release quality gates.
  Both permit the explicit Fabric development source selector; full does not.
  Full/resume select local consumer proof from clean committed sources and
  exact candidate archives. Released Weld 0.20.3 is the tool, not a CI target.
  Remote Git proof requires explicit --gate medex-remote or fabric-remote.
  Weld source CI/minimum require their explicit --gate and sibling checkout.
  This runner performs no push, publication, activation or retained-data reset.
  """
  @mix_overrides ~w(MIX_ENV MIX_EXS MIX_TARGET MIX_DEPS_PATH MIX_LOCKFILE MIX_BUILD_PATH MIX_BUILD_ROOT)
  @outside_services ~w(DATABASE_URL FHIR_BASE_URL SSLKEYLOGFILE)
  @hex_overrides ~w(HEX_API_KEY HEX_TOKEN HEX_API_URL HEX_MIRROR HEX_MIRROR_URL HEX_TRUSTED_MIRROR
                    HEX_TRUSTED_MIRROR_URL HEX_OFFLINE HEX_UNSAFE_HTTPS HEX_UNSAFE_REGISTRY
                    HEX_NO_VERIFY_REPO_ORIGIN)

  def main(argv) do
    case argv do
      ["--help"] ->
        IO.puts(@usage)

      ["verify-proof" | switches] ->
        verify_proof(switches)

      [mode | switches] when mode in ~w(plan dev fast full resume status release) ->
        {opts, [], []} = OptionParser.parse(switches, strict: @switches)
        config = configuration(mode, opts)

        case mode do
          "plan" -> print_plan(config, opts)
          "status" -> status(config)
          _ -> execute(config, mode, opts)
        end

      _ ->
        raise ArgumentError, @usage
    end
  end

  defp configuration(mode, opts) do
    {effective_mode, opts} = restored_options(mode, opts)
    root = Path.expand(opts[:repos] || @default_root)
    jobs = opts[:jobs] || 2
    validate_options!(mode, opts, jobs)

    evidence =
      opts[:evidence] ||
        Path.join(
          System.tmp_dir!(),
          "med-ecosystem-" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
        )

    repos = Map.new(~w(weld med_ex med_fabric), &{&1, Path.join(root, &1)})

    config = %{
      repos: repos,
      jobs: jobs,
      evidence: Path.expand(evidence),
      opts: opts,
      mode: effective_mode,
      invocation: mode
    }

    nodes =
      cond do
        effective_mode == "release" -> release_graph(config) |> Graph.select(opts[:gate])
        mode in ~w(fast dev) -> Graph.fast()
        true -> Graph.select(graph(config), opts[:gate])
      end

    required = nodes |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    Enum.each(required, fn name ->
      path = Map.fetch!(repos, name)

      unless String.trim(Receipt.git!(path, ["rev-parse", "--is-inside-work-tree"])) == "true",
        do: raise("Expected a checkout at #{path}")
    end)

    config
  end

  defp restored_options(mode, opts) when mode in ~w(resume status) do
    evidence = opts[:evidence] || raise("--evidence is required")
    path = Path.join(Path.expand(evidence), "runner-options.json")

    case File.read(path) do
      {:ok, bytes} ->
        %{"mode" => frozen_mode, "options" => frozen} = JSON.decode!(bytes)
        unless frozen_mode in ~w(release full), do: raise("Unsupported saved execution lane")
        saved = Enum.map(frozen, fn {key, value} -> {String.to_existing_atom(key), value} end)
        allowed = ~w(evidence gate no_cache keep_failure jobs artifacts expectations
                      released repos volume enospc_root turnserver)a

        unless Enum.all?(Keyword.keys(opts), &(&1 in allowed)),
          do: raise("Resume preserves the original release selection")

        {frozen_mode, Keyword.merge(saved, opts)}

      {:error, :enoent} ->
        {"full", opts}

      {:error, reason} ->
        raise "Cannot read saved execution lane: #{inspect(reason)}"
    end
  end

  defp restored_options(mode, opts), do: {mode, opts}

  defp validate_options!(mode, opts, jobs) do
    unless jobs in 1..4, do: raise("--jobs must be between 1 and 4")

    if mode in ~w(status resume release) and is_nil(opts[:evidence]),
      do: raise("--evidence is required")

    if mode in ~w(fast dev status) and opts[:gate],
      do: raise("--gate is supported by plan, full and resume; #{mode} has a fixed scope")

    if mode == "release", do: validate_release_options!(opts)
  end

  defp validate_release_options!(opts) do
    validate_release_keys!(Keyword.keys(opts))

    unless not is_nil(opts[:package]) != (opts[:all] == true),
      do: raise("Select exactly one of --package and --all")

    if opts[:preflight], do: raise("Run --preflight through the shell entry point")

    if (opts[:artifacts] || opts[:released]) && is_nil(opts[:expectations]),
      do: raise("Archive inputs require independently resolved --expectations")

    if opts[:artifacts] && opts[:released], do: raise("Select --artifacts or --released")

    Enum.each([:artifacts, :expectations, :released], &validate_release_file!(opts, &1))
  end

  defp validate_release_keys!(keys) do
    allowed =
      ~w(evidence package all preflight turnserver enospc_root artifacts
         expectations released gate)a

    unless Enum.all?(keys, &(&1 in allowed)) and length(keys) == length(Enum.uniq(keys)),
      do: raise("Unknown, duplicate or inapplicable release option")
  end

  defp validate_release_file!(opts, key) do
    path = opts[key]

    if path && not (Path.type(path) == :absolute and File.lstat!(path).type == :regular),
      do: raise("--#{key} requires an absolute regular file")
  end

  defp print_plan(config, opts) do
    if opts[:gate] do
      graph(config)
      |> Graph.select(opts[:gate])
      |> Enum.each(fn {id, _, parents, args} ->
        IO.puts("#{id} follows #{Enum.join(parents, ", ")}: #{inspect(args)}")
      end)
    else
      graph(config)
      |> Graph.select(nil)
      |> Enum.each(fn {id, repo, parents, args} ->
        IO.puts("#{id} (#{repo}) follows #{Enum.join(parents, ", ")}: #{inspect(args)}")
      end)
    end
  end

  defp status(config) do
    unless File.dir?(config.evidence), do: raise("No evidence directory")

    nodes =
      if config.mode == "release", do: release_graph(config), else: Graph.fast() ++ graph(config)

    for {id, _, _, _} <- nodes do
      path = Path.join(config.evidence, id <> ".receipt.json")

      state =
        cond do
          File.regular?(path) -> "recorded (resume validates)"
          File.regular?(log_path(config, id)) -> "unconfirmed"
          true -> "pending"
        end

      IO.puts("#{id} #{state}")
    end
  end

  defp execute(config, mode, opts) do
    ensure_private_evidence_dir!(config.evidence)
    IO.puts("Evidence #{config.evidence}")

    if System.get_env("MEDEX_ECOSYSTEM_LOCKED") == config.evidence do
      run_locked_execution(config, mode, config.opts)
    else
      root = Map.fetch!(config.repos, "med_ex")

      common =
        root
        |> Receipt.git!(["rev-parse", "--path-format=absolute", "--git-common-dir"])
        |> String.trim()

      executable = System.find_executable("flock") || raise("flock is required for qualification")
      script = Path.join(__DIR__, "qualify_ecosystem.sh")

      opts =
        List.flatten(
          Enum.map(opts, fn
            {key, true} ->
              ["--" <> (to_string(key) |> String.replace("_", "-"))]

            {key, value} ->
              ["--" <> (to_string(key) |> String.replace("_", "-")), to_string(value)]
          end)
        )

      inherit = [{~c"MEDEX_ECOSYSTEM_LOCKED", String.to_charlist(config.evidence)}]

      args = [
        "-n",
        Path.join(common, "ecosystem-qc.lock"),
        executable,
        "-n",
        Path.join(config.evidence, ".runner.lock"),
        script,
        mode,
        "--evidence",
        config.evidence
        | drop_evidence(opts)
      ]

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          args: args,
          env: inherit
        ])

      relay(port)
    end
  end

  defp drop_evidence(["--evidence", _ | args]), do: drop_evidence(args)
  defp drop_evidence([arg | args]), do: [arg | drop_evidence(args)]
  defp drop_evidence([]), do: []

  defp relay(port) do
    receive do
      {^port, {:data, bytes}} ->
        IO.write(bytes)
        relay(port)

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        raise "Qualification failed or is locked (exit #{status})"
    end
  end

  defp release_identity(%{mode: "release"} = config, id) do
    root = config.repos["med_ex"]

    matrix =
      root |> Path.join("build_support/release_matrix.json") |> File.read!() |> JSON.decode!()

    scope = Scope.release(matrix, "med_ex", config.opts[:package], config.opts[:all])
    selection = %{"all" => config.opts[:all] == true, "package" => config.opts[:package]}
    declaration = Sources.gate(matrix, id)
    names = Sources.gate_packages(matrix, id)
    names = if "$selection" in names, do: scope.expected_keys, else: names
    native = if "med_ex_rtc" in names, do: ReleaseInputs.native_payload!()

    host =
      if id == "release-report" do
        ReleaseInputs.preflight!(root, config.evidence, scope, selection)
      else
        ReleaseInputs.leaf_preflight!(root, config.evidence, declaration["host_inputs"])
      end

    consumes_archives? =
      id in ~w(release-artifacts release-verify release-installed release-report)

    external =
      if consumes_archives?, do: ReleaseInputs.selected_external!(config.opts, names), else: []

    {host, external, native}
  end

  defp release_identity(_, _), do: nil

  defp release_graph(config) do
    root = config.repos["med_ex"]
    matrix_path = Path.join(root, "build_support/release_matrix.json")
    matrix = matrix_path |> File.read!() |> JSON.decode!()
    scope = Scope.release(matrix, "med_ex", config.opts[:package], config.opts[:all])
    plan_path = Path.join(config.evidence, "release-plan.json")
    report = plan_path |> File.read!() |> JSON.decode!()

    unless report["expected_keys"] == scope.expected_keys and report["stages"] == scope.stages and
             report["inputs"] == scope.inputs and
             report["selection"] == %{
               "all" => config.opts[:all] == true,
               "package" => config.opts[:package]
             },
           do: raise("Release selection differs from preflight")

    unless String.trim(Receipt.git!(root, ["status", "--porcelain"])) == "",
      do: raise("Commit reviewed SDK source and genuine locks before release qualification")

    frozen_options =
      config.opts
      |> Keyword.drop([:gate, :no_cache, :keep_failure, :jobs])
      |> Keyword.put(:evidence, config.evidence)
      |> Map.new()

    record_plan_input!(
      config,
      Path.join(config.evidence, "runner-options.json"),
      JSON.encode!(%{mode: "release", options: frozen_options})
    )

    repositories = Path.join(config.evidence, "source-repositories.json")
    freeze_input!(config, repositories, JSON.encode!(%{"med_ex" => root}))
    expectations = config.opts[:expectations] || Path.join(config.evidence, "expectations.json")
    candidates = Path.join(config.evidence, "candidates")
    manifest = config.opts[:artifacts] || Path.join(candidates, "candidate-inputs.json")
    if config.opts[:expectations], do: validate_release_expectations!(config, scope, expectations)

    nodes =
      Graph.release(matrix, scope, %{
        root: root,
        evidence: config.evidence,
        plan: plan_path,
        repositories: repositories,
        expectations: Path.expand(expectations),
        expectations_ready?: not is_nil(config.opts[:expectations]),
        candidates: candidates,
        manifest: Path.expand(manifest),
        artifacts_ready?: not is_nil(config.opts[:artifacts]),
        released: config.opts[:released],
        enospc_root: config.opts[:enospc_root],
        turnserver: config.opts[:turnserver]
      })

    commands =
      Enum.map(nodes, fn {id, repo, parents, args} ->
        %{id: id, repository: repo, prerequisites: parents, cwd: root, command: args}
      end)

    record_plan_input!(
      config,
      Path.join(config.evidence, "command-plan.json"),
      JSON.encode!(commands)
    )

    nodes
  end

  defp record_plan_input!(%{verify_only: true} = config, path, bytes),
    do: freeze_input!(config, path, bytes)

  defp record_plan_input!(%{invocation: "status"}, _path, _bytes), do: :ok

  defp record_plan_input!(config, path, bytes) do
    case File.read(path) do
      {:ok, ^bytes} ->
        :ok

      {:ok, previous} ->
        verify_plan_update!(Path.basename(path), previous, bytes)

        history = Path.join(config.evidence, "plan-history")
        File.mkdir_p!(history)
        name = Path.basename(path) <> "." <> Receipt.sha256(previous)
        archived = Path.join(history, name)
        unless File.exists?(archived), do: File.write!(archived, previous, [:exclusive, :sync])
        File.write!(path <> ".new", bytes, [:sync])
        File.rename!(path <> ".new", path)

      {:error, :enoent} ->
        File.write!(path, bytes, [:exclusive, :sync])

      {:error, reason} ->
        raise "Cannot retain qualification plan: #{inspect(reason)}"
    end
  end

  defp verify_plan_update!("runner-options.json", previous, bytes) do
    old = JSON.decode!(previous)
    current = JSON.decode!(bytes)
    selection = ~w(all package)

    unless old["mode"] == current["mode"] and
             Map.take(old["options"], selection) == Map.take(current["options"], selection),
           do: raise("Resume cannot replace the saved lane or package selection")
  end

  defp verify_plan_update!(_, _, _), do: :ok

  defp freeze_input!(%{verify_only: true}, path, bytes) do
    unless File.read!(path) == bytes, do: raise("Frozen qualification input changed: #{path}")
  end

  defp freeze_input!(_config, path, bytes) do
    case File.read(path) do
      {:ok, ^bytes} -> :ok
      {:error, :enoent} -> File.write!(path, bytes, [:exclusive])
      _ -> raise "Frozen qualification input changed: #{path}"
    end
  end

  defp ensure_private_evidence_dir!(evidence) do
    unless File.exists?(evidence), do: File.mkdir_p!(evidence)
    {:ok, %{type: :directory, mode: access}} = File.lstat(evidence)
    unless Bitwise.band(access, 0o077) == 0, do: raise("Use a private evidence directory (0700)")
  end

  defp run_locked_execution(config, mode, opts) do
    if mode == "resume" and config.mode == "release", do: refresh_preflight!(config)
    nodes = execution_nodes(config, mode, opts)
    if config.mode == "full", do: persist_integrated_plan!(config, nodes)
    validate_native_inputs!(config, nodes)
    results = Graph.run(nodes, &run_gate(config, &1, &2))

    unless Graph.successful?(results),
      do: raise("Qualification failed; independent results retained")

    IO.puts("Verified #{length(nodes)} gates")
  end

  defp execution_nodes(config, "dev", opts), do: dev_gates(config, opts)
  defp execution_nodes(_config, "fast", _opts), do: Graph.fast()

  defp execution_nodes(%{mode: "release"} = config, mode, opts)
       when mode in ["release", "resume"],
       do: release_graph(config) |> Graph.select(opts[:gate])

  defp execution_nodes(config, _mode, opts), do: graph(config) |> Graph.select(opts[:gate])

  defp refresh_preflight!(config) do
    root = config.repos["med_ex"]
    directory = Path.join(config.evidence, "preflight-" <> run_token())

    selection =
      if config.opts[:all], do: ["--all"], else: ["--package", config.opts[:package]]

    fixture_options =
      for key <- [:turnserver, :enospc_root],
          value = config.opts[key],
          value,
          arg <- ["--" <> String.replace(to_string(key), "_", "-"), value],
          do: arg

    args =
      [
        Path.join(root, "build_support/host_inputs.py"),
        "preflight",
        "--repo",
        "med_ex",
        "--root",
        root,
        "--evidence",
        directory
      ] ++ selection ++ fixture_options

    case System.cmd("python3", args, stderr_to_stdout: true) do
      {output, 0} ->
        IO.write(output)

        for name <- ~w(host-preflight.json release-plan.json) do
          temporary = Path.join(config.evidence, name <> ".new")
          File.cp!(Path.join(directory, name), temporary)
          File.rename!(temporary, Path.join(config.evidence, name))
        end

      {output, status} ->
        raise "Current host preflight failed (#{status}); #{directory}: #{output}"
    end
  end

  defp verify_proof(switches) do
    opts = parse_verify_proof_opts!(switches)
    evidence = Path.expand(opts[:evidence])
    frozen = load_frozen_release_options!(evidence)
    root = Path.expand("..", __DIR__)

    config = %{
      repos: %{"med_ex" => root},
      evidence: evidence,
      opts: frozen,
      jobs: 2,
      mode: "release",
      verify_only: true
    }

    receipts = verify_proof_receipts!(config, evidence)
    names = verify_proof_artifacts!(evidence, opts)

    IO.puts(
      JSON.encode!(%{
        schema: "medex.sdk_source_proof.v1",
        expected_keys: names,
        sdk_source_revision: root |> Receipt.git!(["rev-parse", "HEAD"]) |> String.trim(),
        manifest_sha256: ReleaseInputs.file_digest!(opts[:artifacts]),
        expectations_sha256: ReleaseInputs.file_digest!(opts[:expectations]),
        gate_receipts: receipts
      })
    )
  end

  defp parse_verify_proof_opts!(switches) do
    {opts, [], []} =
      OptionParser.parse(switches,
        strict: [evidence: :string, artifacts: :string, expectations: :string]
      )

    unless Enum.sort(Keyword.keys(opts)) == Enum.sort([:evidence, :artifacts, :expectations]),
      do: raise("verify-proof requires one evidence, artifacts and expectations input")

    opts
  end

  defp load_frozen_release_options!(evidence) do
    %{"mode" => "release", "options" => frozen} =
      evidence |> Path.join("runner-options.json") |> File.read!() |> JSON.decode!()

    frozen = Enum.map(frozen, fn {key, value} -> {String.to_existing_atom(key), value} end)

    unless Path.expand(frozen[:evidence]) == evidence,
      do: raise("SDK proof evidence location differs")

    validate_options!("release", frozen, 2)
    frozen
  end

  defp verify_proof_receipts!(config, evidence) do
    Enum.reduce(release_graph(config), %{}, fn {id, repository, parents, args}, previous ->
      checkout = Map.fetch!(config.repos, repository)
      input = gate_input(config, checkout, id, args, Map.take(previous, parents))
      receipt = Path.join(evidence, id <> ".receipt.json")
      files = gate_outputs(config, checkout, id, log_path(config, id))

      case reusable_gate(config, id, receipt, input, files) do
        {:ok, _details} -> Map.put(previous, id, ReleaseInputs.file_digest!(receipt))
        :miss -> raise("SDK source proof is incomplete or stale at #{id}")
      end
    end)
  end

  defp verify_proof_artifacts!(evidence, opts) do
    installed = evidence |> Path.join("verified-inputs.json") |> File.read!() |> JSON.decode!()
    manifest = opts[:artifacts] |> File.read!() |> JSON.decode!()
    expected = opts[:expectations] |> File.read!() |> JSON.decode!()

    names =
      manifest["expected_keys"] |> Enum.filter(&String.starts_with?(&1, "med_ex")) |> Enum.sort()

    unless proof_scope_matches?(manifest, expected, installed, names),
      do: raise("Consuming lane differs from the completed SDK proof scope")

    _current_files = ReleaseInputs.manifest_files!(opts[:artifacts])
    Enum.each(names, &verify_proof_package!(&1, installed, manifest, expected, opts[:artifacts]))
    names
  end

  defp proof_scope_matches?(manifest, expected, installed, names) do
    manifest["schema"] == "medfabric.detached_inputs.v3" and
      expected["schema"] == "medfabric.release_expectations.v1" and
      manifest["expected_keys"] == expected["expected_keys"] and
      manifest["selection"] == expected["selection"] and
      names == installed["expected_keys"]
  end

  defp verify_proof_package!(name, installed, manifest, expected, artifacts_path) do
    actual = installed["packages"][name]
    entry = manifest["packages"][name]
    approved = expected["packages"][name]

    unless Map.take(actual, ~w(origin source_revision version requirement build sha256)) ==
             Map.take(entry, ~w(origin source_revision version requirement build sha256)) and
             Map.take(actual, ~w(origin source_revision)) ==
               Map.take(approved, ~w(origin source_revision)),
           do: raise("SDK proof identifies different #{name} bytes or provenance")

    if entry["build"] == "weld", do: verify_proof_weld!(entry, actual, artifacts_path)
  end

  defp verify_proof_weld!(entry, actual, artifacts_path) do
    prepared = Path.expand(entry["prepared_release"], Path.dirname(Path.expand(artifacts_path)))

    unless ReleaseInputs.file_digest!(prepared) == actual["prepared"]["release_sha256"],
      do: raise("SDK prepared archive proof changed")
  end

  defp validate_release_expectations!(config, scope, path) do
    document = path |> File.read!() |> JSON.decode!()

    selection = %{
      "repository" => "med_ex",
      "all" => config.opts[:all] == true,
      "package" => config.opts[:package]
    }

    unless document["schema"] == "medfabric.release_expectations.v1" and
             document["selection"] == selection and
             document["expected_keys"] == scope.expected_keys and
             Enum.sort(Map.keys(document["packages"])) == scope.expected_keys,
           do: raise("Independent expectations differ from the selected SDK closure")

    head = config.repos["med_ex"] |> Receipt.git!(["rev-parse", "HEAD"]) |> String.trim()

    matrix =
      config.repos["med_ex"]
      |> Path.join("build_support/release_matrix.json")
      |> File.read!()
      |> JSON.decode!()

    catalog = Map.new(matrix["packages"], &{&1["name"], &1})

    for {name, entry} <- document["packages"], entry["origin"] == "candidate" do
      unless entry["source_revision"] == head,
        do: raise("Candidate source differs from committed SDK HEAD")

      declaration = Map.fetch!(catalog, name)
      version_path = Path.join(declaration["path"], "VERSION") |> String.trim_leading("./")

      previous =
        config.repos["med_ex"]
        |> Receipt.git!(["show", "b55724ea3c48fe570e4e45bfe4eae954d70703c0:" <> version_path])
        |> String.trim()

      unless previous != declaration["version"],
        do: raise("Unchanged #{name} version requires original released archive provenance")
    end
  end

  defp storage_command(config) do
    command = [
      "env",
      "MIX_ENV=test",
      "elixir",
      Path.join(config.repos["med_ex"], "build_support/run_project_qc.exs"),
      "native_test",
      "core/med_capture/test/storage_enospc_test.exs",
      "--include",
      "enospc"
    ]

    if config.opts[:enospc_root],
      do: ["env", "MED_EX_ENOSPC_ROOT=" <> config.opts[:enospc_root] | command],
      else: [
        "bash",
        Path.join(config.repos["med_ex"], "qualification/with_enospc_fixture.sh"),
        config.evidence | command
      ]
  end

  defp graph(config) do
    evidence = config.evidence

    prepare = Path.join(evidence, "candidate-prepare-" <> run_token())
    matrix_args = matrix_command(config, evidence)
    project_script = Path.join(config.repos["med_ex"], "build_support/qualify_projects.sh")

    base = [
      {"weld-ci", "weld", [], ["bash", "-ec", "mix deps.get --check-locked; mix ci"]},
      {"weld-minimum", "weld", [],
       [project_script, "weld-minimum", Path.join(evidence, "minimum-tooling")]},
      {"medex-short", "med_ex", [], [project_script, "sdk", "--checks-only"]},
      {"fabric-short", "med_fabric", [], [project_script, "fabric", "--checks-only"]},
      {"medex-core", "med_ex", [], ["mix", "quality", "--release"]},
      {"medex-enospc", "med_ex", [], storage_command(config)},
      {"medex-prepare", "med_ex", ~w(medex-core),
       ["./build_support/prepare_qualification.sh", prepare]},
      {"medex-matrix", "med_ex", ~w(medex-core medex-prepare), matrix_args},
      {"medex-remote", "med_ex", ~w(medex-prepare),
       [
         "./build_support/qualify_projects.sh",
         "remote",
         Path.join(evidence, "remote-" <> run_token())
       ]},
      {"fabric-remote", "med_fabric", ~w(medex-remote fabric-projects),
       [
         Path.join(config.repos["med_ex"], "build_support/qualify_sources.sh"),
         config.repos["med_ex"],
         Path.join(evidence, "fabric-remote-lanes"),
         "remote"
       ]}
    ]

    declared = declared_leaves(config)
    {early, rest} = Enum.split(declared, 7)
    source_ids = for {id, _, _, _} <- declared, String.starts_with?(id, "fabric-source-"), do: id

    source_report =
      {"fabric-sources", "med_fabric", source_ids,
       [
         "elixir",
         Path.join(config.repos["med_ex"], "build_support/source_matrix_report.exs"),
         evidence
       ]}

    nodes = early ++ base ++ rest ++ [source_report]
    required = nodes |> Graph.select(nil) |> Enum.map(&elem(&1, 0))

    nodes ++
      [
        {"ecosystem-report", "med_ex", required,
         [
           "elixir",
           Path.join(config.repos["med_ex"], "build_support/ecosystem_report.exs"),
           evidence
         ]}
      ]
  end

  defp declared_leaves(config) do
    matrix = release_matrix(config)

    for id <- get_in(matrix, ["qualification_gates", "integration_order"]) do
      declaration = Sources.gate(matrix, id)

      replacements = %{
        "$sdk" => config.repos["med_ex"],
        "$fabric" => config.repos["med_fabric"],
        "$evidence" => config.evidence,
        "$attempt" => run_token(),
        "$artifacts" => config.opts[:artifacts] || "",
        "$expectations" => config.opts[:expectations] || "",
        "$volume" => config.opts[:volume] || "",
        "$enospc_root" => config.opts[:enospc_root] || "",
        "$turnserver" => config.opts[:turnserver] || ""
      }

      args = Enum.map(declaration["argv"], &replace_arguments(&1, replacements))

      {id, declaration["repository"], declaration["prerequisites"], args}
    end
  end

  defp replace_arguments(arg, replacements) do
    Enum.reduce(replacements, arg, fn {key, value}, text ->
      String.replace(text, key, value)
    end)
  end

  defp persist_integrated_plan!(config, nodes) do
    options =
      config.opts
      |> Keyword.drop([:gate, :no_cache, :keep_failure, :jobs])
      |> Keyword.put(:evidence, config.evidence)
      |> Map.new()

    path = Path.join(config.evidence, "runner-options.json")

    if File.exists?(path) do
      %{"mode" => "full"} = path |> File.read!() |> JSON.decode!()
    end

    atomic_json!(path, %{mode: "full", options: options})

    commands =
      Enum.map(nodes, fn {id, repo, parents, argv} ->
        %{
          id: id,
          repository: repo,
          prerequisites: parents,
          cwd: config.repos[repo],
          command: stable_args(config, id, argv),
          scope: Sources.gate(release_matrix(config), id)
        }
      end)

    atomic_json!(Path.join(config.evidence, "active-command-plan.json"), commands)
    # A selected diagnostic cannot replace the required final closure.
    complete = graph(config) |> Graph.select(nil)

    atomic_json!(
      Path.join(config.evidence, "command-plan.json"),
      Enum.map(complete, fn {id, repo, parents, argv} ->
        %{
          id: id,
          repository: repo,
          prerequisites: parents,
          cwd: config.repos[repo],
          command: stable_args(config, id, argv),
          scope: Sources.gate(release_matrix(config), id)
        }
      end)
    )
  end

  defp atomic_json!(path, value) do
    temporary = path <> ".new"
    File.write!(temporary, [JSON.encode_to_iodata!(value), "\n"], [:sync])
    File.rename!(temporary, path)
  end

  defp matrix_command(config, evidence) do
    matrix =
      if config.opts[:no_cache] || config.opts[:strict],
        do: Path.join(evidence, "medex-cells-" <> run_token()),
        else: Path.join(evidence, "medex-cells")

    cond do
      config.opts[:strict] ->
        ["./build_support/check_consumers.sh", "--strict-full", "--evidence", matrix]

      File.dir?(matrix) and !config.opts[:no_cache] ->
        [
          "./build_support/check_consumers.sh",
          "--resume",
          matrix,
          "--jobs",
          to_string(config.jobs)
        ]

      true ->
        [
          "./build_support/check_consumers.sh",
          "--optimized",
          "--evidence",
          matrix,
          "--jobs",
          to_string(config.jobs)
        ]
    end
  end

  defp validate_native_inputs!(config, nodes) do
    ids = Enum.map(nodes, &elem(&1, 0))

    registry? =
      Enum.any?(ids, fn id ->
        "signed-registry" in Sources.gate(release_matrix(config), id)["fixtures"]
      end)

    if registry? do
      path = config.opts[:artifacts]

      unless is_binary(path) and Path.type(path) == :absolute and File.regular?(path),
        do: raise("Native qualification requires --artifacts with an absolute six-tar manifest")

      artifact_identity(config)
    end

    for gate <- ids,
        "owned-ext4" in Sources.gate(release_matrix(config), gate)["fixtures"],
        option <- [:volume] do
      path = config.opts[option]

      unless is_binary(path) and Path.type(path) == :absolute and File.dir?(path),
        do:
          raise(
            "#{gate} requires an existing absolute --#{String.replace(to_string(option), "_", "-")} directory"
          )
    end
  end

  defp artifact_identity(config) do
    manifest = config.opts[:artifacts]
    expected_path = config.opts[:expectations] || raise("Detached proof requires --expectations")
    document = manifest |> File.read!() |> JSON.decode!()
    expected = expected_path |> File.read!() |> JSON.decode!()

    unless integrated_inputs_valid?(document, expected),
      do:
        raise(
          "Integrated proof requires exact six-package v3 inputs and independent expectations"
        )

    Enum.each(document["packages"], &verify_artifact_package!(config, expected, &1))
    ReleaseInputs.external!(config.opts)
  end

  defp integrated_inputs_valid?(document, expected) do
    family = Enum.sort(~w(med_ex med_ex_opus med_ex_rtc mf_exam mf_handheld mf_preview))

    document["schema"] == "medfabric.detached_inputs.v3" and
      expected["schema"] == "medfabric.release_expectations.v1" and
      expected["expected_keys"] == family and
      document["expected_keys"] == family and
      document["selection"] == expected["selection"] and
      Enum.sort(Map.keys(document["packages"])) == family and
      Enum.sort(Map.keys(expected["packages"])) == family
  end

  defp verify_artifact_package!(config, expected, {name, entry}) do
    approved = expected["packages"][name]

    unless entry["origin"] == approved["origin"] and
             entry["source_revision"] == approved["source_revision"],
           do: raise("Archive origin/source differs from independent expectations")

    if entry["origin"] == "candidate", do: verify_candidate_clean_head!(config, name, entry)
  end

  defp verify_candidate_clean_head!(config, name, entry) do
    repository = if name in ~w(med_ex med_ex_opus med_ex_rtc), do: "med_ex", else: "med_fabric"
    checkout = config.repos[repository]
    revision = checkout |> Receipt.git!(["rev-parse", "HEAD"]) |> String.trim()

    unless entry["source_revision"] == revision and
             String.trim(Receipt.git!(checkout, ["status", "--porcelain"])) == "",
           do: raise("Candidate archive differs from clean frozen #{repository} HEAD")
  end

  defp run_token, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  defp dev_gates(config, opts) do
    base = opts[:base] || "HEAD"

    changed =
      Map.new(~w(med_ex med_fabric), fn repo ->
        paths = Scope.changed(config.repos[repo], base)
        if paths != [], do: IO.puts("#{repo}: #{Enum.join(paths, ", ")}")
        {repo, paths != []}
      end)

    Enum.filter(Graph.fast(), fn {_, repo, _, _} -> changed[repo] or changed["med_ex"] end)
  end

  defp run_gate(config, {id, repo, parents, args}, previous) do
    root = Map.fetch!(config.repos, repo)
    if id in ~w(release-report ecosystem-report), do: revalidate_final_closure!(config, id)
    dependencies = Map.take(previous, parents)
    input = gate_input(config, root, id, args, dependencies)
    receipt = Path.join(config.evidence, id <> ".receipt.json")
    log = log_path(config, id)
    outputs = gate_outputs(config, root, id, log)

    case reusable_gate(config, id, receipt, input, outputs) do
      {:ok, details} ->
        IO.puts("REUSED #{id} (#{details["duration_ms"]} ms, matching input and outputs)")

      :miss ->
        execute_gate!(config, id, root, args, dependencies, input, log, receipt)
    end

    receipt |> File.read!() |> Receipt.sha256()
  rescue
    error ->
      root = Map.fetch!(config.repos, repo)

      failure = %{
        gate: id,
        cwd: root,
        command: safe_argv(args),
        error: Exception.format(:error, error, __STACKTRACE__),
        source_revision: root |> Receipt.git!(["rev-parse", "HEAD"]) |> String.trim(),
        cleanup: "not_proven",
        at: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      File.write!(
        Path.join(config.evidence, id <> ".failure.json"),
        [JSON.encode_to_iodata!(failure), "\n"],
        [:sync]
      )

      reraise error, __STACKTRACE__
  end

  defp revalidate_final_closure!(config, final_id) do
    graph = if config.mode == "release", do: release_graph(config), else: graph(config)
    closure = Graph.select(graph, final_id)
    validate_native_inputs!(config, closure)
    verify = %{config | opts: Keyword.put(config.opts, :no_cache, false)}

    _verified =
      closure
      |> Enum.reject(&(elem(&1, 0) == final_id))
      |> Enum.reduce(%{}, fn {id, repository, parents, args}, previous ->
        checkout = Map.fetch!(config.repos, repository)
        input = gate_input(verify, checkout, id, args, Map.take(previous, parents))
        path = Path.join(config.evidence, id <> ".receipt.json")
        outputs = gate_outputs(verify, checkout, id, log_path(config, id))

        case reusable_gate(verify, id, path, input, outputs) do
          {:ok, %{"cleanup" => "complete"}} ->
            Map.put(previous, id, ReleaseInputs.file_digest!(path))

          _ ->
            raise "Final dependency is stale, partial or changed: #{id}"
        end
      end)

    :ok
  end

  defp safe_argv(args) do
    args
    |> Enum.map_reduce(false, fn arg, hide? ->
      next? = Regex.match?(~r/\A--?(password|secret|token|credential|key)\z/i, arg)

      value =
        if hide?,
          do: "[REDACTED]",
          else: String.replace(arg, ~r{(https?://)[^/@[:space:]]+@}, "\\1[REDACTED]@")

      {value, next?}
    end)
    |> elem(0)
  end

  defp reusable_gate(%{opts: opts} = config, id, receipt, input, outputs) do
    with false <- opts[:no_cache] == true,
         {:ok, details} = hit <- Receipt.read(receipt, input, outputs),
         true <- details["generated_inputs"] == generated_inputs(config, id) do
      hit
    else
      _ -> :miss
    end
  end

  defp execute_gate!(config, id, root, args, dependencies, input, log, receipt) do
    IO.puts("RUN #{id}")
    archive_attempt(config, id)
    started = System.monotonic_time(:millisecond)
    duration = run_command!(config, id, args, root, log, started)

    unless gate_input(config, root, id, args, dependencies) == input,
      do: raise("Input drifted during #{id}; see #{log}")

    if id in ~w(release-report ecosystem-report) do
      revalidate_final_closure!(config, id)
      name = if id == "release-report", do: "release-verdict", else: "ecosystem-verdict"

      File.rename!(
        Path.join(config.evidence, name <> ".pending.json"),
        Path.join(config.evidence, name <> ".json")
      )
    end

    tests = log |> File.read!() |> test_count()
    generated = generated_inputs(config, id)

    if "missing" in Map.values(generated),
      do: raise("Required generated proof inputs are missing for #{id}")

    if directory = output_directory(id, args),
      do: File.write!(Path.join(config.evidence, id <> ".output"), directory)

    details = %{
      "duration_ms" => duration,
      "tests" => tests,
      "wall_time_limit_seconds" => wall_time_limit(id),
      "generated_inputs" => generated,
      "cleanup" => "complete"
    }

    Receipt.write!(receipt, input, gate_outputs(config, root, id, log), details)
    IO.puts("PASS #{id} (#{duration} ms, #{tests} reported tests)")
  end

  defp output_directory("sdk-power-loss", [_, _, "--sdk", _, "--evidence", directory | _]),
    do: directory

  defp output_directory(
         "medex-benchmark-" <> _,
         [_, _, "--checkout", _, "--evidence", directory | _]
       ),
       do: directory

  defp output_directory("medex-remote", [_, _, directory]), do: directory

  defp output_directory("medex-matrix", [_, mode, directory | _])
       when mode in ["--evidence", "--resume"],
       do: directory

  defp output_directory("medex-matrix", [_, mode, "--evidence", directory | _])
       when mode in ["--optimized", "--strict-full"], do: directory

  defp output_directory(_, _), do: nil

  defp test_count(output) do
    ~r/^(?:[^|\n]+ \| )?Result: (\d+)(?:\/\d+)? passed(?:, \d+ excluded)?$/m
    |> Regex.scan(output)
    |> Enum.map(fn [_, count] -> String.to_integer(count) end)
    |> Enum.sum()
  end

  defp gate_input(config, root, id, args, parents) do
    stable_args = stable_args(config, id, args)

    Receipt.fingerprint({
      5,
      release_identity(config, id),
      id,
      source_scope(config, root, id),
      Sources.gate(release_matrix(config), id),
      Receipt.toolchain(),
      source_dependencies(config, root, id),
      native_identity(config, id),
      official_registry(System.get_env("HEX_HOME") || Path.join(System.user_home!(), ".hex")),
      fixture_identity(config, id),
      fabric_selection(config, id),
      executable_identity(config, id),
      scoped_native_inputs(config, id),
      stable_args,
      parents,
      Receipt.source(
        config.repos["med_ex"],
        ~w(build_support/qualification_receipt.exs build_support/qualification_sources.exs
           build_support/qualification_command.sh build_support/qualification_process.py)
      )
    })
  end

  defp stable_args(config, id, args) do
    case id do
      "medex-matrix" ->
        [id, config.opts[:strict] == true]

      id when id in ~w(medex-prepare medex-remote) ->
        Enum.take(args, 1)

      "sdk-power-loss" ->
        [
          id,
          config.repos["med_ex"],
          System.get_env("MED_EX_POWER_LOSS_IMAGE"),
          System.get_env("MED_EX_POWER_LOSS_GUEST_MANIFEST"),
          System.get_env("MED_EX_POWER_LOSS_SSH_KEY")
        ]

      "medex-benchmark-" <> _ ->
        [id, config.repos["med_ex"], "isolated-build-and-dependencies"]

      _ ->
        args
    end
  end

  defp source_dependencies(config, root, id) do
    revision =
      if id in ~w(release-expectations release-artifacts release-report
                  ecosystem-report medex-remote),
        do: Receipt.git!(root, ["rev-parse", "HEAD"])

    remote = if id == "medex-remote", do: verified_remote!(root)

    declaration = Sources.gate(release_matrix(config), id)
    paths = declaration["sdk_source_pathspecs"] || []
    dependent_sdk = if paths != [], do: Receipt.source(config.repos["med_ex"], paths)

    {revision, remote, dependent_sdk}
  end

  defp native_identity(config, id) do
    declaration = Sources.gate(release_matrix(config), id)

    if "signed-registry" in declaration["fixtures"],
      do: ReleaseInputs.selected_external!(config.opts, declaration["packages"])
  end

  defp fabric_selection(config, id)
       when id in ~w(fabric-tests fabric-projects fabric-sources fabric-remote) do
    {selector_identity(config), Sources.selected(config.repos["med_fabric"]),
     case id do
       "fabric-tests" -> fabric_context_locks(config, [:test])
       "fabric-projects" -> fabric_context_locks(config, [:dev, :test, :prod])
       _ -> nil
     end}
  end

  defp fabric_selection(_, _), do: nil

  defp source_scope(config, root, id) do
    if String.starts_with?(id, "fabric-") and config.mode not in ["fast", "dev"] do
      selector = Path.join(root, ".mix_sources.json")

      unless File.lstat(selector) == {:error, :enoent} do
        raise "Use a default Fabric checkout for ecosystem qualification"
      end
    end

    Sources.gate_source(root, release_matrix(config), id)
  end

  defp release_matrix(config) do
    config.repos["med_ex"]
    |> Path.join("build_support/release_matrix.json")
    |> File.read!()
    |> JSON.decode!()
  end

  defp scoped_native_inputs(config, id) do
    packages = Sources.gate_packages(release_matrix(config), id)

    if Enum.any?(packages, &(&1 in ~w(med_ex_opus med_ex_rtc mf_preview $selection))),
      do: native_inputs(),
      else: nil
  end

  defp official_registry(hex) do
    case :file.consult(String.to_charlist(Path.join(hex, "hex.config"))) do
      {:ok, terms} -> {hex, public_coordinates(terms, [])}
      {:error, :enoent} -> {hex, []}
      _ -> raise "Cannot verify Hex configuration"
    end
  end

  defp public_coordinates(terms, path) when is_map(terms),
    do: public_coordinates(Map.to_list(terms), path)

  defp public_coordinates(terms, path) when is_list(terms) do
    Enum.flat_map(terms, fn
      {key, value} when key in [:public_key, "public_key", :url, "url"] ->
        digest =
          if key in [:public_key, "public_key"] do
            Receipt.fingerprint(value)
          else
            uri = value |> to_string() |> URI.parse()
            {uri.scheme, uri.host, uri.port, uri.path}
          end

        [{path ++ [key], digest}]

      {key, value} when is_map(value) or is_list(value) ->
        public_coordinates(value, path ++ [key])

      _ ->
        []
    end)
    |> Enum.sort()
  end

  defp verified_remote!(root) do
    sha = root |> Receipt.git!(["rev-parse", "HEAD"]) |> String.trim()

    remote =
      Receipt.git!(root, [
        "ls-remote",
        "--exit-code",
        "https://github.com/nshkrdotcom/med_ex.git",
        "refs/heads/main",
        "refs/heads/projection/v2/med_ex"
      ])

    rows = remote |> String.split("\n", trim: true) |> Enum.map(&String.split(&1, "\t"))
    refs = Map.new(rows, fn [commit, ref] -> {ref, commit} end)

    unless refs["refs/heads/main"] == sha,
      do: raise("Remote MedEx source differs from local HEAD")

    for app <- ["med_ex"] do
      ref = "refs/heads/projection/v2/#{app}"
      local = root |> Receipt.git!(["rev-parse", ref]) |> String.trim()
      unless refs[ref] == local, do: raise("Remote projection differs: #{ref}")
    end

    refs
  end

  defp gate_outputs(config, root, id, log) do
    Map.new([log | extra_gate_outputs(config, root, id)], &{&1, &1})
  end

  defp extra_gate_outputs(config, _root, "medex-matrix"),
    do: pointer_outputs(config, "medex-matrix", "*.{json,log,pem}")

  defp extra_gate_outputs(_config, root, id) when id in ["medex-prepare", "sdk-package-prepare"],
    do: prepared_outputs(root, "med_ex")

  defp extra_gate_outputs(config, _root, "rtc-source:" <> _ = id) do
    for environment <- ~w(dev test prod),
        do: Path.join(config.evidence, id <> "-srtp-" <> environment <> ".json")
  end

  defp extra_gate_outputs(config, _root, "release-expectations"),
    do: [Path.join(config.evidence, "expectations.json")]

  defp extra_gate_outputs(config, _root, "release-artifacts"),
    do: release_artifact_outputs(config)

  defp extra_gate_outputs(config, _root, "release-verify"),
    do: [Path.join(config.evidence, "verified-inputs.json")]

  defp extra_gate_outputs(config, _root, "release-report"),
    do: [Path.join(config.evidence, "release-verdict.json")]

  defp extra_gate_outputs(config, _root, "release-installed"),
    do: release_installed_outputs(config)

  defp extra_gate_outputs(config, _root, "sdk-package-" <> transport = id)
       when transport in ~w(direct live full prepared tracked),
       do: consumer_outputs(Path.join(config.evidence, id), ["base"])

  defp extra_gate_outputs(config, _root, "medex-remote"),
    do: pointer_outputs(config, "medex-remote", "**/*.{json,log}")

  defp extra_gate_outputs(config, _root, "fabric-sources"),
    do: [Path.join(config.evidence, "source-matrix.json")]

  defp extra_gate_outputs(config, _root, "ecosystem-report"),
    do: [Path.join(config.evidence, "ecosystem-verdict.json")]

  defp extra_gate_outputs(config, _root, "sdk-power-loss"),
    do: power_loss_outputs(config)

  defp extra_gate_outputs(config, _root, "medex-benchmark-" <> _ = id),
    do: pointer_outputs(config, id, "*.{json,log}")

  defp extra_gate_outputs(config, _root, id) do
    declaration = Sources.gate(release_matrix(config), id)

    if declaration["leaf_entrypoint"] == "ops/qualification_leaf.sh" do
      result = Path.join([config.evidence, "leaves", id, "result.json"])

      [result | leaf_output_paths!(result, id, declaration["required_leaf_outputs"])]
    else
      []
    end
  end

  defp leaf_output_paths!(result, id, required_outputs) do
    report = result |> File.read!() |> JSON.decode!()

    verify_leaf_result!(report, id)

    attempt = report["attempt"]
    paths = Map.keys(report["outputs"])

    unless is_binary(attempt) and Path.type(attempt) == :absolute and
             Enum.all?(
               paths,
               &(Path.type(&1) == :absolute and
                   String.starts_with?(&1, attempt <> "/"))
             ),
           do: raise("Invalid proof path")

    required = Enum.map(required_outputs, &Path.join(attempt, &1))
    unless Enum.all?(required, &(&1 in paths)), do: raise("Missing mandatory leaf proof")
    {:ok, actual} = Receipt.digests(Map.new(paths, &{&1, &1}))
    unless actual == report["outputs"], do: raise("Changed leaf proof bytes")
    paths
  rescue
    _ -> [result <> ".invalid-proof"]
  end

  defp verify_leaf_result!(report, id) do
    unless report["schema"] == "medfabric.qualification_leaf.v1" and
             report["gate"] == id and report["status"] == "passed" and
             report["cleanup"] == "complete" and is_map(report["outputs"]) and
             map_size(report["outputs"]) > 0,
           do: raise("Invalid leaf proof")
  end

  defp release_artifact_outputs(config) do
    directory = Path.join(config.evidence, "candidates")
    manifest = Path.join(directory, "candidate-inputs.json")

    referenced =
      if File.regular?(manifest),
        do: Enum.map(ReleaseInputs.manifest_files!(manifest), &elem(&1, 0)),
        else: []

    [manifest, Path.join(directory, "verified-inputs.json") | referenced]
  end

  defp release_installed_outputs(config) do
    matrix =
      config.repos["med_ex"]
      |> Path.join("build_support/release_matrix.json")
      |> File.read!()
      |> JSON.decode!()

    scope = Scope.release(matrix, "med_ex", config.opts[:package], config.opts[:all])

    profiles =
      for {profile, names} <- [
            base: ["med_ex"],
            opus: ["med_ex_opus"],
            rtc: ["med_ex_rtc"],
            both: ~w(med_ex med_ex_opus med_ex_rtc)
          ],
          Enum.all?(names, &(&1 in scope.expected_keys)),
          do: to_string(profile)

    directory = Path.join(config.evidence, "installed")

    common =
      for file <- ~w(verified-inputs.json expectations.json registry.json),
          do: Path.join(directory, file)

    roles =
      for profile <- profiles,
          file <- ["installed-#{profile}.json", "installed-#{profile}.log"],
          do: Path.join(directory, file)

    standalone =
      if "med_ex" in scope.expected_keys do
        [
          Path.join(directory, "installed-standalone.log"),
          Path.join(directory, "standalone-installed/installed-mix.lock"),
          Path.join(directory, "standalone-installed/recorded-software-source.pcm")
        ]
      else
        []
      end

    native =
      if "med_ex_rtc" in scope.expected_keys do
        inputs =
          for profile <- profiles,
              profile in ["rtc", "both"],
              do: Path.join(directory, "registry-#{profile}-srtp-input.json")

        reports =
          for file <-
                ~w(srtp-source-input.json srtp-source.log srtp-source-test.log
                              srtp-source-modules.json srtp-source.mix.lock installed-srtp-source.json),
              do: Path.join(directory, file)

        inputs ++ reports
      else
        []
      end

    common ++ roles ++ standalone ++ native ++ consumer_outputs(directory, profiles, "registry")
  end

  defp consumer_outputs(directory, profiles, transport \\ nil) do
    transport = transport || String.replace_prefix(Path.basename(directory), "sdk-package-", "")

    Enum.flat_map(profiles, fn profile ->
      logs =
        for suffix <- ~w(resolve.log tree.log compile.log test.log inputs.json),
            do: Path.join(directory, "#{transport}-#{profile}-#{suffix}")

      lock =
        if transport in ~w(direct live full prepared) and profile == "base",
          do: [],
          else: [Path.join(directory, "#{transport}-#{profile}.mix.lock")]

      logs ++ lock ++ [Path.join(directory, "modules-#{profile}.json")]
    end)
  end

  defp prepared_outputs(root, app) do
    state = Path.join([root, ".weld", "v2"])
    current = Path.join([state, "current", app])

    case File.read(current) do
      {:ok, bytes} ->
        %{"schema" => "weld.current/2", "artifact" => ^app, "bundle_id" => identity} =
          JSON.decode!(bytes)

        unless Regex.match?(~r/\A[0-9a-f]{64}\z/, identity),
          do: raise("Invalid Weld current bundle identity")

        bundle = Path.join([state, "bundles", app, identity])

        [
          current
          | Path.wildcard(Path.join(bundle, "**/*"), match_dot: true)
            |> Enum.filter(&File.regular?/1)
        ]

      _ ->
        [current]
    end
  end

  defp power_loss_outputs(config) do
    pointer = Path.join(config.evidence, "sdk-power-loss.output")

    case File.read(pointer) do
      {:ok, directory} ->
        paths =
          try do
            power_loss_proof_paths!(directory)
          rescue
            _ -> [Path.join(directory, "power-loss.json.invalid-proof")]
          end

        [pointer | paths]

      _ ->
        [pointer]
    end
  end

  defp power_loss_proof_paths!(directory) do
    path = Path.join(directory, "power-loss.json")
    report = path |> File.read!() |> JSON.decode!()
    cases = ~w(after_append after_sync roll_preamble_sync roll_directory_sync)

    unless report["schema"] == "medex.power_loss.v1" and report["status"] == "passed" and
             report["verdict"] == "PASS" and report["executed"] == true and
             Enum.map(report["cases"], & &1["case"]) == cases,
           do: raise("Power-loss proof incomplete")

    required = [path | Enum.flat_map(report["cases"], &power_loss_case_paths!(directory, &1))]

    retained =
      Path.wildcard(Path.join(directory, "**/*"), match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.reject(&(Path.basename(&1) in ~w(os-overlay.qcow2 owned-data.qcow2)))

    Enum.uniq(required ++ retained)
  end

  defp power_loss_case_paths!(directory, item) do
    case_path = Path.join([directory, item["case"], "case.json"])
    {:ok, digest} = Receipt.file_sha256(case_path)

    unless item["report"] == item["case"] <> "/case.json" and digest == item["sha256"],
      do: raise("Power-loss case identity changed")

    detail = case_path |> File.read!() |> JSON.decode!()

    unless detail["status"] == "passed" and detail["verdict"] == "PASS",
      do: raise("Power-loss case failed")

    root = Path.dirname(case_path)
    {sealed, snapshots, logs} = verify_power_loss_outputs!(root, detail)

    [
      case_path,
      sealed,
      Path.join(root, "known-receipt.mej1"),
      Path.join(root, "descriptor.mej1") | snapshots ++ logs
    ]
  end

  defp verify_power_loss_outputs!(root, detail) do
    sealed = Path.join(root, "unclean-data.qcow2")
    {:ok, digest} = Receipt.file_sha256(sealed)

    unless detail["unclean_data_snapshot"]["path"] == "unclean-data.qcow2" and
             detail["unclean_data_snapshot"]["sha256"] == digest,
           do: raise("Unclean disk proof changed")

    snapshots =
      for {name, hash} <- detail["snapshot_sha256"] do
        unless Regex.match?(~r/\A[0-9]{8}\.mec4\z/, name),
          do: raise("Invalid snapshot chunk name")

        chunk = Path.join([root, "snapshot", "f1", name])
        {:ok, ^hash} = Receipt.file_sha256(chunk)
        chunk
      end

    logs =
      for command <- detail["commands"],
          key <- ~w(stdout stderr stdin_file),
          name = command[key],
          name do
        unless Path.basename(name) == name, do: raise("Invalid case log path")
        Path.join(root, name)
      end

    {sealed, snapshots, logs}
  end

  defp pointer_outputs(config, id, pattern) do
    pointer = Path.join(config.evidence, id <> ".output")

    case File.read(pointer) do
      {:ok, directory} -> [pointer | Path.wildcard(Path.join(directory, pattern))]
      _ -> []
    end
  end

  # Aggregate setup/build/acceptance time, separate from unchanged source lag,
  # startup, media authority and exact 1740-second soak requirements.
  defp wall_time_limit(id) do
    matrix = Path.join(__DIR__, "release_matrix.json") |> File.read!() |> JSON.decode!()
    Sources.gate(matrix, id)["wall_time_limit_seconds"] || 2400
  end

  defp run_command!(config, id, args, root, log, started) do
    [program | argv] = args
    executable = Path.join(__DIR__, "qualification_command.sh")

    service =
      System.get_env() |> Map.keys() |> Enum.filter(&String.starts_with?(&1, ["MF_", "PG"]))

    removed =
      Enum.map(
        Enum.uniq(service ++ @outside_services ++ @mix_overrides ++ @hex_overrides),
        &{&1, false}
      )

    env = [
      {"PATH", System.fetch_env!("PATH")},
      {"MED_QC_KEEP_FAILURE", if(config.opts[:keep_failure], do: "1", else: "0")}
      | removed
    ]

    File.write!(
      Path.join(config.evidence, id <> ".command.json"),
      JSON.encode_to_iodata!(%{
        gate: id,
        cwd: root,
        argv: safe_argv(args),
        started_at: DateTime.utc_now() |> DateTime.to_iso8601(),
        wall_time_limit_seconds: wall_time_limit(id)
      }),
      [:sync]
    )

    File.open!(log, [:write], fn file ->
      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          cd: root,
          env:
            Enum.map(env, fn {key, value} ->
              {String.to_charlist(key),
               if(value == false, do: false, else: String.to_charlist(value))}
            end),
          args:
            lock_options(config, id) ++
              [Integer.to_string(wall_time_limit(id)), program | argv]
        ])

      exit = read_command(port, file, started, started + 60_000)
      if exit != 0, do: raise("Gate exited #{exit}; private log #{log}")
      System.monotonic_time(:millisecond) - started
    end)
  end

  defp lock_options(config, id) do
    declaration = Sources.gate(release_matrix(config), id)

    if "host-lock" in declaration["fixtures"] do
      {uid, 0} = System.cmd("id", ["-u"])
      ["--lock", "/tmp/med-release-host-" <> String.trim(uid) <> ".lock"]
    else
      []
    end
  end

  defp read_command(port, file, started, next) do
    now = System.monotonic_time(:millisecond)
    if now >= next, do: IO.puts("Working #{div(now - started, 1000)} s")
    next = if now >= next, do: now + 60_000, else: next

    receive do
      {^port, {:data, bytes}} ->
        IO.binwrite(file, bytes)
        read_command(port, file, started, next)

      {^port, {:exit_status, exit}} ->
        exit
    after
      max(next - now, 0) -> read_command(port, file, started, next)
    end
  end

  defp archive_attempt(config, id) do
    owned_outputs =
      case id do
        "release-installed" ->
          ["installed"]

        "sdk-package-prepare" ->
          ["sdk-prepared"]

        "release-expectations" ->
          ["expectations.json"]

        "release-verify" ->
          ["verified-inputs.json"]

        "sdk-package-" <> transport when transport in ~w(direct live full prepared tracked) ->
          [id]

        _ ->
          []
      end

    existing =
      (Enum.map(owned_outputs, &Path.join(config.evidence, &1)) ++
         [Path.join([config.evidence, "leaves", id, "result.json"])] ++
         Enum.map(
           [".log", ".receipt.json", ".output", ".command.json", ".failure.json"],
           &Path.join(config.evidence, id <> &1)
         ))
      |> Enum.filter(&File.exists?/1)

    if existing != [] do
      directory = Path.join([config.evidence, "attempts", id <> "-" <> run_token()])
      File.mkdir_p!(directory)
      Enum.each(existing, &File.rename!(&1, Path.join(directory, Path.basename(&1))))
    end
  end

  defp fabric_context_locks(config, environments) do
    Mix.start()
    previous = Mix.env()

    projects = [
      mf_domain: "core/domain",
      mf_store: "core/store",
      mf_interop: "core/interop",
      mf_exam: "apps/exam",
      mf_handheld: "apps/handheld",
      mf_preview: "apps/preview"
    ]

    try do
      for environment <- environments, {app, project} <- projects do
        Mix.env(environment)
        directory = Path.join(config.repos["med_fabric"], project)

        Mix.Project.in_project(app, directory, fn _ ->
          path = Path.expand(Mix.Project.config()[:lockfile] || "mix.lock")
          {project, environment, path, File.read(path)}
        end)
      end
    after
      Mix.env(previous)
    end
  end

  defp generated_inputs(config, id) do
    paths =
      case id do
        id when id in ["medex-prepare", "sdk-package-prepare"] -> [".weld/v2/live/med_ex"]
        "medex-matrix" -> [".weld/v2/live/med_ex", ".weld/v2/full/med_ex/project"]
        _ -> []
      end

    Map.new(paths, fn relative ->
      path = Path.join(config.repos["med_ex"], relative)

      digest =
        if File.dir?(path), do: Sources.path(path), else: "missing"

      {relative, digest}
    end)
  end

  defp selector_identity(config) do
    path = Path.join(config.repos["med_fabric"], ".mix_sources.json")

    case File.lstat(path) do
      {:error, :enoent} -> :default
      {:ok, %{type: :regular}} -> path |> File.read!() |> Receipt.sha256()
      _ -> raise("Source selector must be a regular file")
    end
  end

  defp fixture_identity(_config, "sdk-power-loss") do
    files =
      for name <- ~w(MED_EX_POWER_LOSS_IMAGE MED_EX_POWER_LOSS_GUEST_MANIFEST
                           MED_EX_POWER_LOSS_SSH_KEY) do
        path = System.get_env(name)
        value = if path, do: {Path.expand(path), stable_stat(path), Receipt.file_sha256(path)}
        {name, value}
      end

    {files, :os.version(), stable_stat("/dev/kvm")}
  end

  defp fixture_identity(config, id) do
    if id in ~w(sdk-source-launcher sdk-source-host-inputs sdk-source-native-payload
                sdk-source-ordering release-report release-expectations),
      do: nil,
      else: receipt_fixture_identity(config)
  end

  defp stable_stat(path) do
    case File.stat(path) do
      {:ok, stat} ->
        Map.take(stat, [:type, :size, :mode, :uid, :gid, :inode, :major_device, :minor_device])

      other ->
        other
    end
  end

  defp receipt_fixture_identity(config) do
    path =
      System.get_env("MEDEX_RECEIPT_VECTORS") ||
        Path.join(config.repos["med_ex"], "core/med_core/test/fixtures/receipt_vectors_v3.json")

    {:ok, %{type: :regular}} = File.lstat(path)
    bytes = File.read!(path)
    hash = Receipt.sha256(bytes)

    unless hash == "36abb605ece072b8ad59e47c119975abb0c8bd17921605e707aac74e7d1adae7",
      do: raise("Receipt fixture hash differs")

    {Path.expand(path), hash}
  end

  defp native_inputs do
    settings = ~w(CC CXX CPPFLAGS CFLAGS CXXFLAGS LDFLAGS ERL_COMPILER_OPTIONS
      MAKEFLAGS MIX_REBAR3 CMAKE_TOOLCHAIN_FILE PKG_CONFIG_PATH MED_EX_OPUS_TARBALL
      AR RANLIB MED_EX_OPUS_CONFIGURE_FLAGS LD_LIBRARY_PATH MED_EX_SRTP_PREBUILT_TARBALL)
    archive = System.get_env("MED_EX_OPUS_TARBALL")

    srtp =
      if System.get_env("MED_EX_SRTP_PREBUILT_TARBALL"),
        do: ReleaseInputs.native_payload!()

    {Enum.map(settings, &{&1, System.get_env(&1)}),
     if(archive, do: {archive, File.read(archive)}), srtp}
  end

  defp executable_identity(%{mode: "release"}, _id), do: :recorded_selected_preflight

  defp executable_identity(_config, id) do
    tools = ~w(git bash python3 node cc pkg-config mix elixir)

    tools =
      if id == "sdk-power-loss",
        do: tools ++ ~w(qemu-system-x86_64 qemu-img ssh ssh-keygen),
        else: tools

    tools =
      if String.starts_with?(id, "fabric-"),
        do: tools ++ ~w(pg_config initdb postgres psql chromium chromium-browser turnserver java),
        else: tools

    Enum.map(tools, fn name ->
      case System.find_executable(name) do
        nil -> {name, :unavailable}
        path -> {name, path, path |> File.read!() |> Receipt.sha256()}
      end
    end)
  end

  defp log_path(config, id), do: Path.join(config.evidence, id <> ".log")
end

MedEx.Build.EcosystemQC.main(System.argv())
