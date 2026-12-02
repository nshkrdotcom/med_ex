ExUnit.start()
Code.require_file("ecosystem_graph.exs", __DIR__)
Code.require_file("qualification_receipt.exs", __DIR__)
Code.require_file("qualification_scope.exs", __DIR__)
Code.require_file("release_inputs.exs", __DIR__)

defmodule MedEx.EcosystemGraphTest do
  use ExUnit.Case, async: true
  alias MedEx.Build.{EcosystemGraph, QualificationReceipt, QualificationScope, ReleaseInputs}

  @nodes [
    {"weld-ci", "weld", [], []},
    {"medex-core", "med_ex", [], []},
    {"medex-prepare", "med_ex", ["medex-core"], []},
    {"medex-remote", "med_ex", ["medex-prepare"], []},
    {"fabric-projects", "med_fabric", [], []},
    {"fabric-sources", "med_fabric", ["medex-prepare", "fabric-projects"], []},
    {"fabric-remote", "med_fabric", ["medex-remote", "fabric-projects"], []}
  ]

  test "release selection and preflight derive the same six closures and ordered inputs" do
    root = Path.expand("..", __DIR__)

    matrix =
      root |> Path.join("build_support/release_matrix.json") |> File.read!() |> JSON.decode!()

    for name <- ~w(med_ex med_ex_opus med_ex_rtc mf_exam mf_handheld mf_preview) do
      repository = if String.starts_with?(name, "med_ex"), do: "med_ex", else: "med_fabric"
      scope = QualificationScope.release(matrix, repository, name, false)

      {output, 0} =
        System.cmd("python3", [
          Path.join(__DIR__, "host_inputs.py"),
          "plan",
          "--repo",
          repository,
          "--package",
          name,
          "--root",
          root
        ])

      plan = JSON.decode!(output)
      assert scope.expected_keys == plan["expected_keys"]
      assert scope.stages == plan["stages"]
      assert scope.inputs == plan["inputs"]
    end

    for {repository, count} <- [{"med_ex", 3}, {"med_fabric", 6}] do
      assert length(QualificationScope.release(matrix, repository, nil, true).expected_keys) ==
               count
    end

    for {repository, package, all} <- [
          {"med_ex", nil, false},
          {"med_ex", "med_ex", true},
          {"med_ex", "mf_exam", false},
          {"unknown", "med_ex", false}
        ] do
      assert_raise ArgumentError, fn ->
        QualificationScope.release(matrix, repository, package, all)
      end
    end
  end

  test "SDK selected command graphs need no Fabric checkout and preserve source dependencies" do
    matrix = __DIR__ |> Path.join("release_matrix.json") |> File.read!() |> JSON.decode!()

    opts = %{
      root: "/absent-independent/med_ex",
      evidence: "/private/evidence",
      plan: "/private/evidence/release-plan.json",
      repositories: "/private/repos.json",
      expectations: "/private/expected.json",
      expectations_ready?: true,
      candidates: "/private/candidates",
      manifest: "/private/manifest.json",
      artifacts_ready?: false,
      released: "/original/released.json",
      enospc_root: nil,
      turnserver: "/private/turnserver"
    }

    for package <- ~w(med_ex med_ex_opus med_ex_rtc) do
      scope = QualificationScope.release(matrix, "med_ex", package, false)
      nodes = EcosystemGraph.release(matrix, scope, opts)
      indices = nodes |> Enum.with_index() |> Map.new(fn {{id, _, _, _}, i} -> {id, i} end)

      for {id, repository, parents, command} <- nodes do
        assert repository == "med_ex"
        assert Enum.all?(parents, &(Map.fetch!(indices, &1) < Map.fetch!(indices, id)))
        refute String.contains?(Enum.join(command, " "), "med_fabric")
      end

      assert Map.has_key?(indices, "release-installed")
      assert Map.has_key?(indices, "sdk-storage") == (package == "med_ex")
      assert Map.has_key?(indices, "sdk-package-prepare") == (package == "med_ex")
      assert Map.has_key?(indices, "opus-source-characterization") == (package == "med_ex_opus")
      assert Map.has_key?(indices, "rtc-source-characterization") == (package == "med_ex_rtc")
      assert Map.has_key?(indices, "rtc-relay") == (package == "med_ex_rtc")

      if package == "med_ex_opus" do
        {_, _, _, artifact_command} = Enum.find(nodes, &(elem(&1, 0) == "release-artifacts"))
        assert "--released" in artifact_command
        refute Enum.any?(nodes, fn {_, _, _, command} -> "--transport" in command end)
      end
    end
  end

  @tag :tmp_dir
  test "replaced measured objects and substituted archives invalidate release inputs", %{
    tmp_dir: root
  } do
    binary = Path.join(root, "decoder.so")
    File.write!(binary, "actual fixture bytes")

    measured = [
      %{
        "measured" => %{
          "linked" => [%{"path" => binary, "sha256" => ReleaseInputs.file_digest!(binary)}]
        }
      }
    ]

    assert :ok = ReleaseInputs.recheck!(measured)
    File.write!(binary, "replacement")

    assert_raise RuntimeError, ~r/Recorded host input changed/, fn ->
      ReleaseInputs.recheck!(measured)
    end

    manifest = Path.join(root, "manifest.json")

    File.write!(
      manifest,
      JSON.encode!(%{
        "packages" => %{
          "med_ex_rtc" => %{
            "archive" => binary,
            "sha256" => ReleaseInputs.file_digest!(binary)
          }
        }
      })
    )

    assert [{^binary, _}] = ReleaseInputs.manifest_files!(manifest)
    File.write!(binary, "same-version substitution")

    assert_raise RuntimeError, ~r/Archive checksum changed/, fn ->
      ReleaseInputs.manifest_files!(manifest)
    end
  end

  @tag :tmp_dir
  test "a PASS log without complete SDK gate receipts cannot prove a candidate dependency", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "run.log"), "PASS release-installed\n")
    manifest = Path.join(root, "manifest.json")
    expected = Path.join(root, "expectations.json")
    File.write!(manifest, "{}")
    File.write!(expected, "{}")

    {output, status} =
      System.cmd(
        "elixir",
        [
          Path.join(__DIR__, "qualify_ecosystem.exs"),
          "verify-proof",
          "--evidence",
          root,
          "--artifacts",
          manifest,
          "--expectations",
          expected
        ],
        stderr_to_stdout: true
      )

    assert status != 0
    refute String.contains?(output, "medex.sdk_source_proof.v1")
    assert Path.wildcard(Path.join(root, "*.receipt.json")) == []
  end

  test "consumer scope requires neither Weld CI nor a published remote commit" do
    ids = @nodes |> EcosystemGraph.select(nil) |> Enum.map(&elem(&1, 0))
    assert ids == ~w(medex-core medex-prepare fabric-projects fabric-sources)
    assert Enum.all?(EcosystemGraph.select(@nodes, nil), &(elem(&1, 1) != "weld"))

    assert @nodes |> EcosystemGraph.select("fabric-remote") |> Enum.map(&elem(&1, 0)) ==
             ~w(medex-core medex-prepare medex-remote fabric-projects fabric-remote)

    assert_raise KeyError, fn -> EcosystemGraph.select(@nodes, "unknown") end
  end

  test "a real command failure blocks descendants but independent work completes" do
    parent = self()

    results =
      @nodes
      |> EcosystemGraph.select(nil)
      |> EcosystemGraph.run(fn {id, _, _, _}, dependencies ->
        send(parent, {:ran, id, dependencies})

        {_, status} =
          System.cmd("sh", ["-c", if(id == "medex-core", do: "exit 7", else: "exit 0")])

        if status != 0, do: raise("command exited #{status}")
        "receipt-#{id}"
      end)

    assert results["medex-core"] == {:failed, "command exited 7"}
    assert results["medex-prepare"] == {:blocked, ["medex-core"]}
    assert results["fabric-projects"] == {:ok, "receipt-fabric-projects"}
    assert results["fabric-sources"] == {:blocked, ["medex-prepare"]}
    refute EcosystemGraph.successful?(results)
    assert_received {:ran, "medex-core", %{}}
    assert_received {:ran, "fabric-projects", %{}}
    refute_received {:ran, "medex-prepare", _}
  end

  test "only exact unchanged input and output reuse a passing receipt" do
    root = Path.join(System.tmp_dir!(), "ecosystem-receipt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    log = Path.join(root, "pass.log")
    receipt = Path.join(root, "pass.receipt.json")
    File.write!(log, "real gate output\n")
    input = QualificationReceipt.fingerprint({2, "source", "lock", "tool", "fixture"})
    QualificationReceipt.write!(receipt, input, %{"log" => log}, %{"exit" => 0})
    assert {:ok, _} = QualificationReceipt.read(receipt, input, %{"log" => log})

    for changed <- ["source", "lock", "tool", "fixture"] do
      refute match?(
               {:ok, _},
               QualificationReceipt.read(
                 receipt,
                 QualificationReceipt.fingerprint({input, changed}),
                 %{"log" => log}
               )
             )
    end

    File.write!(log, "changed output\n")
    assert :miss = QualificationReceipt.read(receipt, input, %{"log" => log})
  end

  test "development runs only ordinary source tests, never release prerequisites" do
    assert EcosystemGraph.fast() == [
             {"medex-tests", "med_ex", [], ["mix", "test"]},
             {"fabric-tests", "med_fabric", [], ["mix", "test"]}
           ]

    release_ids = MapSet.new(@nodes, &elem(&1, 0))
    assert Enum.all?(EcosystemGraph.fast(), &(not MapSet.member?(release_ids, elem(&1, 0))))
  end

  @tag :tmp_dir
  test "native receipts bind required reports and locks, not the installed build tree", %{
    tmp_dir: root
  } do
    on_exit(fn -> File.rm_rf!(root) end)

    files = QualificationReceipt.native_outputs(root, "fabric-native")
    outputs = Map.new(files, &{&1, &1})
    receipt = Path.join(root, "gate.receipt.json")
    input = QualificationReceipt.fingerprint(:native)

    for path <- files do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "proof")
    end

    # Generated JSON symlinks must not make a successful native gate unrecordable.
    build = Path.join(root, "consumers/exam/_build/generated.json")
    File.mkdir_p!(Path.dirname(build))
    File.ln_s!("missing-target", build)

    assert Path.join(root, "native.json") in files
    assert Path.join(root, "detached.json") in files
    assert Path.join(root, "installed/exam-mix.lock") in files
    assert Path.join(root, "installed/preview-srtp-prod.json") in files
    assert Path.join(root, "installed/preview-srtp-test.json") in files
    assert Path.join(root, "detached.json.inputs/combined-mix.lock") in files
    assert Path.join(root, "detached.json.inputs/combined-srtp-test.json") in files
    refute build in files
    assert :ok = QualificationReceipt.write!(receipt, input, outputs, %{})
    assert {:ok, %{}} = QualificationReceipt.read(receipt, input, outputs)

    lock = Path.join(root, "installed/exam-mix.lock")
    File.write!(lock, "changed lock")
    assert :miss = QualificationReceipt.read(receipt, input, outputs)
    File.write!(lock, "proof")
    assert {:ok, %{}} = QualificationReceipt.read(receipt, input, outputs)

    required = Path.join(root, "detached.json")
    File.rm!(required)
    assert :miss = QualificationReceipt.read(receipt, input, outputs)

    assert_raise RuntimeError,
                 ~r/Cannot record qualification output .*detached.json: :enoent/,
                 fn ->
                   QualificationReceipt.write!(receipt, input, outputs, %{})
                 end

    File.ln_s!(Path.join(root, "native.json"), required)

    assert_raise RuntimeError,
                 ~r/Cannot record qualification output .*detached.json:.*not_regular/,
                 fn ->
                   QualificationReceipt.write!(receipt, input, outputs, %{})
                 end
  end

  test "both soak receipts require filesystem, reports and role locks, not detached release proof" do
    for gate <- ~w(fabric-soak-off fabric-soak-isolated) do
      files = QualificationReceipt.native_outputs("/evidence", gate)
      assert "/evidence/native.json" in files
      assert "/evidence/exit-status" in files
      assert "/evidence/filesystem.txt" in files
      assert "/evidence/installed/preview-mix.lock" in files
      assert "/evidence/installed/preview-srtp-prod.json" in files
      assert "/evidence/installed/preview-srtp-test.json" in files
      refute "/evidence/detached.json" in files
    end
  end
end
