defmodule MedEx.Build.EcosystemGraph do
  @moduledoc false
  @separate ~w(weld-ci weld-minimum medex-remote fabric-remote sdk-power-loss
               fabric-soak-diagnostic)

  # Development feedback never substitutes for the release graph.
  def fast do
    [
      {"medex-tests", "med_ex", [], ["mix", "test"]},
      {"fabric-tests", "med_fabric", [], ["mix", "test"]}
    ]
  end

  # Build the selected release command graph from the matrix's stage ownership.
  # Source suites remain independent; archive proof follows their real results.
  def release(matrix, scope, opts) do
    root = opts.root
    sources = release_sources(matrix, scope, opts)
    source_ids = Enum.map(sources, &elem(&1, 0))
    extras = Enum.flat_map(scope.stages, &release_stage(&1, opts, sources))
    expectations = release_expectations(root, opts)
    expectation_ids = Enum.map(expectations, &elem(&1, 0))
    artifacts = release_artifacts(root, scope, opts, source_ids ++ expectation_ids)
    artifact_ids = Enum.map(artifacts, &elem(&1, 0))

    verification =
      release_verification(root, opts, source_ids ++ expectation_ids ++ artifact_ids, extras)

    nodes = sources ++ extras ++ expectations ++ artifacts ++ verification

    nodes ++
      [
        {"release-report", "med_ex", Enum.map(nodes, &elem(&1, 0)),
         ["elixir", Path.join(root, "build_support/release_report.exs"), opts.evidence]}
      ]
  end

  defp release_sources(matrix, scope, opts) do
    root = opts.root
    qc = Path.join(root, "build_support/run_project_qc.exs")

    for stage <- scope.stages,
        project <- get_in(matrix, ["qualification_host", "stages", stage, "projects"]) do
      id = stage <> ":" <> if(project == ".", do: "root", else: String.replace(project, "/", "_"))
      {id, "med_ex", [], release_source_command(stage, root, project, qc, opts.evidence, id)}
    end
  end

  defp release_source_command("rtc-source", root, project, qc, evidence, id) do
    [
      "bash",
      "-ec",
      "cd \"$1\"; elixir \"$2\" setup --locked; for env in dev test prod; do MIX_ENV=\"$env\" bash \"$3\" \"$1\" \"$4-$env.json\"; done; elixir \"$2\" quality --release",
      "project-qc",
      Path.join(root, project),
      qc,
      Path.join(root, "build_support/prepare_srtp_input.sh"),
      Path.join(evidence, id <> "-srtp")
    ]
  end

  defp release_source_command(_stage, root, project, qc, _evidence, _id) do
    [
      "bash",
      "-ec",
      "cd \"$1\"; elixir \"$2\" setup --locked; elixir \"$2\" quality --release",
      "project-qc",
      Path.join(root, project),
      qc
    ]
  end

  defp release_expectations(_root, %{expectations_ready?: true}), do: []

  defp release_expectations(root, opts) do
    [
      {"release-expectations", "med_ex", [],
       [
         "elixir",
         Path.join(root, "build_support/detached_artifacts.exs"),
         "expectations",
         Path.join(root, "build_support/release_matrix.json"),
         opts.plan,
         opts.repositories,
         "-",
         opts.expectations
       ]}
    ]
  end

  defp release_artifacts(_root, _scope, %{artifacts_ready?: true}, _deps), do: []

  defp release_artifacts(root, scope, opts, deps) do
    preparation = if "med_ex" in scope.packages, do: ["sdk-package-prepare"], else: []

    [
      {"release-artifacts", "med_ex", deps ++ preparation,
       [
         Path.join(root, "build_support/prepare_candidates.sh"),
         "build",
         opts.candidates,
         "--selection",
         opts.plan,
         "--expectations",
         opts.expectations
       ] ++ if(opts.released, do: ["--released", opts.released], else: [])}
    ]
  end

  defp release_verification(root, opts, deps, extras) do
    [
      {"release-verify", "med_ex", deps,
       [
         "elixir",
         Path.join(root, "build_support/detached_artifacts.exs"),
         "inputs",
         Path.join(root, "build_support/release_matrix.json"),
         opts.manifest,
         opts.expectations,
         Path.join(opts.evidence, "verified-inputs.json")
       ]},
      {"release-installed", "med_ex", ["release-verify"] ++ Enum.map(extras, &elem(&1, 0)),
       [
         Path.join(root, "build_support/check_consumers.sh"),
         "--registry",
         "--registry-manifest",
         opts.manifest,
         "--registry-expectations",
         opts.expectations,
         "--verify-installed",
         "--evidence",
         Path.join(opts.evidence, "installed")
       ]}
    ]
  end

  defp release_stage(stage, opts, sources) do
    parents =
      for {id, _, _, _} <- sources, String.starts_with?(id, source_stage(stage) <> ":"), do: id

    node = fn id, required, command -> {id, "med_ex", Enum.uniq(parents ++ required), command} end
    stage_nodes(stage, opts, node)
  end

  defp stage_nodes("sdk-source", _opts, node) do
    [
      node.("sdk-source-python", [], [
        "python3",
        "-m",
        "unittest",
        "discover",
        "-s",
        "qualification",
        "-p",
        "test_*.py"
      ]),
      node.("sdk-source-vectors", [], ["python3", "qualification/generate_vectors.py", "--check"]),
      node.("sdk-source-resume", [], [
        "python3",
        "-m",
        "unittest",
        "discover",
        "-s",
        "build_support",
        "-p",
        "*resume_test.py"
      ]),
      node.("sdk-source-golden-js", [], [
        "node",
        "--test",
        "qualification/golden_vectors_test.mjs"
      ]),
      node.("sdk-source-ordering", [], ["python3", "qualification/check_ordering_model.py"]),
      node.("sdk-source-launcher", [], ["python3", "build_support/release_launcher_test.py"]),
      node.("sdk-source-host-inputs", [], ["python3", "build_support/host_inputs_test.py"]),
      node.("sdk-source-native-payload", [], [
        "python3",
        "build_support/stage_srtp_payload_test.py"
      ])
    ]
  end

  defp stage_nodes("sdk-package", opts, node) do
    prepare =
      node.("sdk-package-prepare", [], [
        "./build_support/prepare_qualification.sh",
        Path.join(opts.evidence, "sdk-prepared")
      ])

    architecture =
      node.("sdk-package-architecture", ["sdk-package-prepare"], [
        "./build_support/check_architecture.sh",
        Path.join(opts.root, ".weld/v2/full/med_ex/project")
      ])

    cells =
      for transport <- ~w(direct live full prepared tracked) do
        node.("sdk-package-" <> transport, ["sdk-package-prepare"], [
          "./build_support/check_consumers.sh",
          "--transport",
          transport,
          "--profile",
          "base",
          "--evidence",
          Path.join(opts.evidence, "sdk-package-" <> transport)
        ])
      end

    [prepare, architecture | cells]
  end

  defp stage_nodes("sdk-storage", opts, node) do
    qc = Path.join(opts.root, "build_support/run_project_qc.exs")

    command = [
      "env",
      "MIX_ENV=test",
      "elixir",
      qc,
      "native_test",
      "core/med_capture/test/storage_enospc_test.exs",
      "--include",
      "enospc"
    ]

    command =
      if opts.enospc_root,
        do: ["env", "MED_EX_ENOSPC_ROOT=" <> opts.enospc_root | command],
        else: [
          "bash",
          Path.join(opts.root, "qualification/with_enospc_fixture.sh"),
          opts.evidence | command
        ]

    [node.("sdk-storage", [], command)]
  end

  defp stage_nodes("opus-source", opts, node) do
    qc = Path.join(opts.root, "build_support/run_project_qc.exs")
    project = Path.join(opts.root, "extensions/med_ex_opus")

    [
      node.("opus-source-characterization", [], [
        "bash",
        "-ec",
        "cd \"$1\"; MIX_ENV=test elixir \"$2\" native_test test/characterization/port_submit.exs",
        "opus-characterization",
        project,
        qc
      ]),
      node.("opus-source-oracle", [], [
        "bash",
        "-ec",
        "cd \"$1\"; python3 test/native_protocol_test.py _build/test/lib/med_ex_opus/priv/opus_encoder; python3 test/decoder_input_test.py",
        "opus-oracle",
        project
      ])
    ]
  end

  defp stage_nodes("rtc-relay", opts, node) do
    qc = Path.join(opts.root, "build_support/run_project_qc.exs")

    relay =
      ["python3", Path.join(opts.root, "build_support/host_inputs.py"), "relay"] ++
        if(opts.turnserver, do: ["--turnserver", opts.turnserver], else: [])

    [
      node.(
        "rtc-relay",
        [],
        relay ++
          [
            "--",
            "bash",
            "-ec",
            "cd \"$1\"; MIX_ENV=test elixir \"$2\" native_test --only turn --include turn",
            "rtc-relay",
            Path.join(opts.root, "extensions/med_ex_rtc"),
            qc
          ]
      )
    ]
  end

  defp stage_nodes(stage, _opts, _node) when stage in ~w(opus-package rtc-package) do
    # Exact archive/registry proof is shared by release-installed. Do not
    # rebuild a retained released adapter version as a replacement archive.
    []
  end

  defp stage_nodes("rtc-source", opts, node) do
    qc = Path.join(opts.root, "build_support/run_project_qc.exs")

    [
      node.("rtc-source-characterization", [], [
        "bash",
        "-ec",
        "cd \"$1\"; MIX_ENV=test elixir \"$2\" native_test test/characterization/lifecycle_faults.exs",
        "rtc-characterization",
        Path.join(opts.root, "extensions/med_ex_rtc"),
        qc
      ])
    ]
  end

  defp stage_nodes(stage, _opts, _node),
    do: raise(ArgumentError, "Unknown SDK release stage #{stage}")

  defp source_stage("sdk-" <> _), do: "sdk-source"
  defp source_stage("opus-" <> _), do: "opus-source"
  defp source_stage("rtc-" <> _), do: "rtc-source"

  def select(nodes, nil), do: Enum.reject(nodes, &(elem(&1, 0) in @separate))

  def select(nodes, id) do
    by_id = Map.new(nodes, &{elem(&1, 0), &1})
    required = prerequisites(by_id, id, MapSet.new())
    Enum.filter(nodes, &MapSet.member?(required, elem(&1, 0)))
  end

  def run(nodes, callback) do
    Enum.reduce(nodes, %{}, fn {id, _, parents, _} = node, results ->
      failed = Enum.reject(parents, &match?({:ok, _}, Map.get(results, &1)))

      result =
        if failed == [], do: execute(callback, node, results, parents), else: {:blocked, failed}

      report(id, result)
      Map.put(results, id, result)
    end)
  end

  defp execute(callback, node, results, parents) do
    previous = Map.new(parents, fn parent -> {parent, elem(results[parent], 1)} end)
    {:ok, callback.(node, previous)}
  rescue
    exception -> {:failed, Exception.message(exception)}
  catch
    kind, reason -> {:failed, "#{kind}: #{inspect(reason)}"}
  end

  def successful?(results), do: Enum.all?(results, fn {_, result} -> match?({:ok, _}, result) end)

  defp report(_id, {:ok, _}), do: :ok
  defp report(id, {:failed, message}), do: IO.puts("FAILED #{id}: #{message}")
  defp report(id, {:blocked, parents}), do: IO.puts("BLOCKED #{id}: #{Enum.join(parents, ", ")}")

  defp prerequisites(nodes, id, seen) do
    if MapSet.member?(seen, id) do
      seen
    else
      {_, _, parents, _} = Map.fetch!(nodes, id)
      Enum.reduce(parents, MapSet.put(seen, id), &prerequisites(nodes, &1, &2))
    end
  end
end
