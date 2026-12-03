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
      mode: mode
    }

    nodes =
      cond do
        mode == "release" -> release_graph(config)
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
      ~w(evidence package all preflight turnserver enospc_root artifacts expectations released)a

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

    for {id, _, _, _} <- Graph.fast() ++ graph(config) do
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
      run_locked_execution(config, mode, opts)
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

  defp release_identity(%{mode: "release"} = config) do
    root = config.repos["med_ex"]

    matrix =
      root |> Path.join("build_support/release_matrix.json") |> File.read!() |> JSON.decode!()

    scope = Scope.release(matrix, "med_ex", config.opts[:package], config.opts[:all])
    selection = %{"all" => config.opts[:all] == true, "package" => config.opts[:package]}
    native = if "med_ex_rtc" in scope.expected_keys, do: ReleaseInputs.native_payload!()

    {ReleaseInputs.preflight!(root, config.evidence, scope, selection),
     ReleaseInputs.external!(config.opts), native}
  end

  defp release_identity(_), do: nil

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

    frozen_options = config.opts |> Keyword.put(:evidence, config.evidence) |> Map.new()

    freeze_input!(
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

    freeze_input!(config, Path.join(config.evidence, "command-plan.json"), JSON.encode!(commands))
    nodes
  end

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
    nodes = execution_nodes(config, mode, opts)
    validate_native_inputs!(config, nodes)
    results = Graph.run(nodes, &run_gate(config, &1, &2))

    unless Graph.successful?(results),
      do: raise("Qualification failed; independent results retained")

    IO.puts("Verified #{length(nodes)} gates")
  end

  defp execution_nodes(config, "dev", opts), do: dev_gates(config, opts)
  defp execution_nodes(_config, "fast", _opts), do: Graph.fast()
  defp execution_nodes(config, "release", _opts), do: release_graph(config)
  defp execution_nodes(config, _mode, opts), do: graph(config) |> Graph.select(opts[:gate])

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

  defp graph(config) do
    evidence = config.evidence

    prepare = Path.join(evidence, "candidate-prepare-" <> run_token())
    matrix_args = matrix_command(config, evidence)
    project_script = Path.join(config.repos["med_ex"], "build_support/qualify_projects.sh")

    [
      {"weld-ci", "weld", [], ["bash", "-ec", "mix deps.get --check-locked; mix ci"]},
      {"weld-minimum", "weld", [],
       [project_script, "weld-minimum", Path.join(evidence, "minimum-tooling")]},
      {"medex-short", "med_ex", [], [project_script, "sdk", "--checks-only"]},
      {"fabric-short", "med_fabric", [], [project_script, "fabric", "--checks-only"]},
      {"medex-core", "med_ex", [], ["mix", "quality", "--release"]},
      {"medex-enospc", "med_ex", ~w(medex-core),
       [
         "bash",
         "-ec",
         "MED_EX_ENOSPC_ROOT=\"$1\" mix test core/med_capture/test/storage_enospc_test.exs --include enospc",
         "enospc",
         config.opts[:enospc_root] || ""
       ]},
      {"medex-prepare", "med_ex", ~w(medex-core),
       ["./build_support/prepare_qualification.sh", prepare]},
      {"medex-matrix", "med_ex", ~w(medex-core medex-prepare), matrix_args},
      {"medex-remote", "med_ex", ~w(medex-prepare),
       [
         "./build_support/qualify_projects.sh",
         "remote",
         Path.join(evidence, "remote-" <> run_token())
       ]},
      {"fabric-projects", "med_fabric", [], ["mix", "quality", "--release"]},
      {"fabric-sources", "med_fabric", ~w(medex-matrix fabric-projects),
       [
         Path.join(config.repos["med_ex"], "build_support/qualify_sources.sh"),
         config.repos["med_ex"],
         Path.join(evidence, "fabric-lanes"),
         "local"
       ]},
      {"fabric-remote", "med_fabric", ~w(medex-remote fabric-projects),
       [
         Path.join(config.repos["med_ex"], "build_support/qualify_sources.sh"),
         config.repos["med_ex"],
         Path.join(evidence, "fabric-remote-lanes"),
         "remote"
       ]},
      {"fabric-native", "med_fabric", ~w(medex-core fabric-projects),
       native_command(config, "native", [])},
      {"fabric-soak-off", "med_fabric", ~w(fabric-native medex-enospc),
       soak_command(config, "off")},
      {"fabric-soak-isolated", "med_fabric", ~w(fabric-soak-off),
       soak_command(config, "isolated")}
    ]
  end

  defp native_command(config, label, args) do
    keep = if config.opts[:keep_failure], do: ["--keep-failure"], else: []

    ["./ops/qc_native.sh", "--evidence", Path.join(config.evidence, label <> "-" <> run_token())] ++
      args ++
      [
        "--artifacts",
        config.opts[:artifacts] || "",
        "--expectations",
        config.opts[:expectations] || ""
      ] ++ keep
  end

  defp soak_command(config, preview) do
    native_command(config, "soak-" <> preview, [
      "--suite",
      "soak",
      "--preview",
      preview,
      "--seconds",
      "1740",
      "--volume",
      config.opts[:volume] || ""
    ])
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

    if Enum.any?(ids, &(&1 in ~w(fabric-native fabric-soak-off fabric-soak-isolated))) do
      path = config.opts[:artifacts]

      unless is_binary(path) and Path.type(path) == :absolute and File.regular?(path),
        do: raise("Native qualification requires --artifacts with an absolute six-tar manifest")

      artifact_identity(config)
    end

    for {gate, option} <- [{"medex-enospc", :enospc_root}, {"fabric-soak-off", :volume}],
        gate in ids do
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

  defp stable_native_args(["--evidence", _ | rest]), do: stable_native_args(rest)
  defp stable_native_args([arg | rest]), do: [arg | stable_native_args(rest)]
  defp stable_native_args([]), do: []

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
      "generated_inputs" => generated
    }

    Receipt.write!(receipt, input, gate_outputs(config, root, id, log), details)
    IO.puts("PASS #{id} (#{duration} ms, #{tests} reported tests)")
  end

  defp output_directory(id, [_, "--evidence", directory | _])
       when id in ~w(fabric-native fabric-soak-off fabric-soak-isolated), do: directory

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
      4,
      release_identity(config),
      id,
      source_scope(config, root, id),
      Receipt.toolchain(),
      source_dependencies(config, root, id),
      native_identity(config, id),
      official_registry(System.get_env("HEX_HOME") || Path.join(System.user_home!(), ".hex")),
      fixture_identity(config),
      fabric_selection(config, id),
      executable_identity(config, id),
      native_inputs(),
      stable_args,
      parents,
      Receipt.source(config.repos["med_ex"], ["build_support"])
    })
  end

  defp stable_args(config, id, args) do
    case id do
      "medex-matrix" ->
        [id, config.opts[:strict] == true]

      id when id in ~w(medex-prepare medex-remote) ->
        Enum.take(args, 1)

      id when id in ~w(fabric-native fabric-soak-off fabric-soak-isolated) ->
        stable_native_args(args)

      _ ->
        args
    end
  end

  defp source_dependencies(config, root, id) do
    revision =
      if id in ~w(medex-prepare medex-matrix medex-remote),
        do: Receipt.git!(root, ["rev-parse", "HEAD"])

    remote = if id == "medex-remote", do: verified_remote!(root)

    dependent_sdk =
      if String.starts_with?(id, "fabric-"),
        do: Receipt.source(config.repos["med_ex"])

    {revision, remote, dependent_sdk}
  end

  defp native_identity(config, id)
       when id in ~w(fabric-native fabric-soak-off fabric-soak-isolated),
       do: artifact_identity(config)

  defp native_identity(_, _), do: nil

  defp fabric_selection(config, "fabric-" <> _ = id) do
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

    Receipt.source(root)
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

  defp extra_gate_outputs(config, _root, "release-installed"),
    do: release_installed_outputs(config)

  defp extra_gate_outputs(config, _root, "sdk-package-" <> transport = id)
       when transport in ~w(direct live full prepared tracked),
       do: consumer_outputs(Path.join(config.evidence, id), ["base"])

  defp extra_gate_outputs(config, _root, id)
       when id in ~w(fabric-native fabric-soak-off fabric-soak-isolated),
       do: native_pointer_outputs(config, id)

  defp extra_gate_outputs(config, _root, "medex-remote"),
    do: pointer_outputs(config, "medex-remote", "**/*.{json,log}")

  defp extra_gate_outputs(_config, _root, _id), do: []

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

  defp native_pointer_outputs(config, id) do
    pointer = Path.join(config.evidence, id <> ".output")

    with {:ok, %{type: :regular}} <- File.lstat(pointer),
         {:ok, directory} <- File.read(pointer) do
      [pointer | Receipt.native_outputs(directory, id)]
    else
      _ -> [pointer]
    end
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
  defp wall_time_limit(id) when id in ~w(fabric-native fabric-soak-off fabric-soak-isolated),
    do: 5400

  defp wall_time_limit(_id), do: 2400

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
      {"PATH",
       if(config.mode == "release", do: System.fetch_env!("PATH"), else: postgres_path())},
      {"MED_QC_KEEP_FAILURE", if(config.opts[:keep_failure], do: "1", else: "0")}
      | removed
    ]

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
          args: [Integer.to_string(wall_time_limit(id)), program | argv]
        ])

      exit = read_command(port, file, started, started + 15_000)
      if exit != 0, do: raise("Gate exited #{exit}; private log #{log}")
      System.monotonic_time(:millisecond) - started
    end)
  end

  defp read_command(port, file, started, next) do
    now = System.monotonic_time(:millisecond)
    if now >= next, do: IO.puts("Working #{div(now - started, 1000)} s")
    next = if now >= next, do: now + 15_000, else: next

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

  defp postgres_path do
    path = System.fetch_env!("PATH")

    case System.find_executable("pg_config") do
      nil ->
        path

      executable ->
        case System.cmd(executable, ["--bindir"]) do
          {bin, 0} -> String.trim(bin) <> ":" <> path
          _ -> path
        end
    end
  end

  defp archive_attempt(config, id) do
    existing =
      Enum.map([".log", ".receipt.json", ".output"], &Path.join(config.evidence, id <> &1))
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

  defp fixture_identity(config) do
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
      AR RANLIB MED_EX_OPUS_CONFIGURE_FLAGS LD_LIBRARY_PATH MED_EX_SRTP_PREBUILT_EXPECTATIONS)
    archive = System.get_env("MED_EX_OPUS_TARBALL")

    srtp =
      if System.get_env("MED_EX_SRTP_PREBUILT_EXPECTATIONS"),
        do: ReleaseInputs.native_payload!()

    {Enum.map(settings, &{&1, System.get_env(&1)}),
     if(archive, do: {archive, File.read(archive)}), srtp}
  end

  defp executable_identity(%{mode: "release"}, _id), do: :recorded_selected_preflight

  defp executable_identity(_config, id) do
    tools = ~w(git bash python3 node cc pkg-config mix elixir)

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
