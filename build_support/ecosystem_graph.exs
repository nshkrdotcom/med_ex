defmodule MedEx.Build.EcosystemGraph do
  @moduledoc false
  @separate ~w(weld-ci weld-minimum medex-remote fabric-remote)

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
    qc = Path.join(root, "build_support/run_project_qc.exs")

    sources =
      for stage <- scope.stages,
          project <- get_in(matrix, ["qualification_host", "stages", stage, "projects"]) do
        id =
          stage <> ":" <> if(project == ".", do: "root", else: String.replace(project, "/", "_"))

        command =
          if stage == "rtc-source" do
            [
              "bash",
              "-ec",
              "cd \"$1\"; elixir \"$2\" setup --locked; for env in dev test prod; do MIX_ENV=\"$env\" bash \"$3\" \"$1\" \"$4-$env.json\"; done; elixir \"$2\" quality --release",
              "project-qc",
              Path.join(root, project),
              qc,
              Path.join(root, "build_support/prepare_srtp_input.sh"),
              Path.join(opts.evidence, id <> "-srtp")
            ]
          else
            [
              "bash",
              "-ec",
              "cd \"$1\"; elixir \"$2\" setup --locked; elixir \"$2\" quality --release",
              "project-qc",
              Path.join(root, project),
              qc
            ]
          end

        {id, "med_ex", [], command}
      end

    source_ids = Enum.map(sources, &elem(&1, 0))
    extras = Enum.flat_map(scope.stages, &release_stage(&1, opts, sources))
    expectation_id = if opts.expectations_ready?, do: [], else: ["release-expectations"]

    expectations =
      if opts.expectations_ready?,
        do: [],
        else: [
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

    preparation = if "med_ex" in scope.packages, do: ["sdk-package-prepare"], else: []

    artifacts =
      if opts.artifacts_ready?,
        do: [],
        else: [
          {"release-artifacts", "med_ex", source_ids ++ expectation_id ++ preparation,
           [
             Path.join(root, "build_support/prepare_candidates.sh"),
             "build",
             opts.candidates,
             "--selection",
             opts.plan,
             "--expectations",
             opts.expectations
           ] ++
             if(opts.released, do: ["--released", opts.released], else: [])}
        ]

    artifact_ids = if opts.artifacts_ready?, do: [], else: ["release-artifacts"]

    verification = [
      {"release-verify", "med_ex", source_ids ++ expectation_id ++ artifact_ids,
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

    sources ++ extras ++ expectations ++ artifacts ++ verification
  end

  defp release_stage(stage, opts, sources) do
    parents =
      for {id, _, _, _} <- sources, String.starts_with?(id, source_stage(stage) <> ":"), do: id

    root = opts.root
    qc = Path.join(root, "build_support/run_project_qc.exs")
    node = fn id, required, command -> {id, "med_ex", Enum.uniq(parents ++ required), command} end

    case stage do
      "sdk-source" ->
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

      "sdk-package" ->
        prepare =
          node.("sdk-package-prepare", [], [
            "./build_support/prepare_qualification.sh",
            Path.join(opts.evidence, "sdk-prepared")
          ])

        architecture =
          node.("sdk-package-architecture", ["sdk-package-prepare"], [
            "./build_support/check_architecture.sh",
            Path.join(root, ".weld/v2/full/med_ex/project")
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

      "sdk-storage" ->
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
              Path.join(root, "qualification/with_enospc_fixture.sh"),
              opts.evidence | command
            ]

        [node.(stage, [], command)]

      "opus-source" ->
        project = Path.join(root, "extensions/med_ex_opus")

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

      "rtc-relay" ->
        relay =
          ["python3", Path.join(root, "build_support/host_inputs.py"), "relay"] ++
            if(opts.turnserver, do: ["--turnserver", opts.turnserver], else: [])

        [
          node.(
            stage,
            [],
            relay ++
              [
                "--",
                "bash",
                "-ec",
                "cd \"$1\"; MIX_ENV=test elixir \"$2\" native_test --only turn --include turn",
                "rtc-relay",
                Path.join(root, "extensions/med_ex_rtc"),
                qc
              ]
          )
        ]

      stage when stage in ~w(opus-package rtc-package) ->
        # Exact archive/registry proof is shared by release-installed. Do not
        # rebuild a retained released adapter version as a replacement archive.
        []

      "rtc-source" ->
        [
          node.("rtc-source-characterization", [], [
            "bash",
            "-ec",
            "cd \"$1\"; MIX_ENV=test elixir \"$2\" native_test test/characterization/lifecycle_faults.exs",
            "rtc-characterization",
            Path.join(root, "extensions/med_ex_rtc"),
            qc
          ])
        ]

      _ ->
        raise ArgumentError, "Unknown SDK release stage #{stage}"
    end
  end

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
