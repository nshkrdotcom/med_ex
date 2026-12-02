Code.require_file("../../build_support/check_consumers.exs", __DIR__)

defmodule MedEx.ConsumerCheckTest do
  use ExUnit.Case, async: true

  test "consumer receipts retain passed and excluded ExUnit counts" do
    assert MedEx.ConsumerCheck.test_results!(
             "Finished in 1 second\nResult: 11 passed, 1 excluded\n"
           ) ==
             %{"tests" => 11, "excluded" => 1}

    assert MedEx.ConsumerCheck.test_results!("Result: 4 passed\n") ==
             %{"tests" => 4, "excluded" => 0}

    for output <- [
          "",
          "Result: 0 passed, 1 excluded",
          "Result: 1/2 passed",
          "Result: 1 passed\nResult: 2 passed"
        ] do
      assert_raise RuntimeError, ~r/Expected one passing ExUnit summary/, fn ->
        MedEx.ConsumerCheck.test_results!(output)
      end
    end
  end

  test "registry package selection accepts one source and requires a registry command" do
    for selection <- [
          [],
          [projected_packages: true],
          [prepared_packages: true],
          [registry_manifest: "candidate-inputs.json", registry_expectations: "expectations.json"]
        ] do
      assert :ok =
               MedEx.ConsumerCheck.validate_options!([registry: true] ++ selection, ["true"])
    end

    invoker = Path.expand("../..", __DIR__)

    assert :ok =
             MedEx.ConsumerCheck.validate_options!(
               [registry: true, projected_packages: true, weld_invoker: invoker],
               ["true"]
             )

    for {options, command} <- [
          {[projected_packages: true], []},
          {[projected_packages: true], ["true"]},
          {[registry: true, projected_packages: true], []},
          {[registry: true, projected_packages: true, prepared_packages: true], ["true"]},
          {[registry_manifest: "candidate-inputs.json"], ["true"]},
          {[registry: true, registry_manifest: "candidate-inputs.json", prepared_packages: true],
           ["true"]},
          {[registry: true, registry_manifest: "candidate-inputs.json", projected_packages: true],
           ["true"]},
          {[registry: true, weld_invoker: invoker], ["true"]},
          {[registry: true, projected_packages: true, weld_invoker: "relative"], ["true"]},
          {[registry: true, projected_packages: true, weld_invoker: __DIR__], ["true"]}
        ] do
      assert_raise ArgumentError, fn ->
        MedEx.ConsumerCheck.validate_options!(options, command)
      end
    end
  end

  test "selected registry rejects mismatched and duplicate selectors before executing tools" do
    assert :ok =
             MedEx.ConsumerCheck.validate_options!(
               [registry: true, projected_packages: true, package: "med_ex"],
               ["true"]
             )

    assert :ok =
             MedEx.ConsumerCheck.validate_options!(
               [
                 registry: true,
                 registry_manifest: "inputs.json",
                 registry_expectations: "expected.json",
                 verify_installed: true
               ],
               []
             )

    for opts <- [
          [registry: true, registry_manifest: "inputs.json"],
          [registry: true, registry_expectations: "expected.json"],
          [registry: true, package: "mf_exam"],
          [registry: true, package: "med_ex", package: "med_ex"],
          [package: "med_ex"],
          [registry: true, verify_installed: true]
        ] do
      assert_raise ArgumentError, fn -> MedEx.ConsumerCheck.validate_options!(opts, ["true"]) end
    end
  end

  @tag :tmp_dir
  test "candidate registry uses pinned third-party locks, never an official family fallback", %{
    tmp_dir: root
  } do
    first = Path.join(root, "first.lock")
    second = Path.join(root, "second.lock")
    checksum = String.duplicate("a", 64)
    entry = {:hex, :jason, "1.4.5", checksum, [:mix], [], "hexpm", checksum}
    family = {:hex, :mf_exam, "0.2.0", checksum, [:mix], [], "hexpm", checksum}
    File.write!(first, inspect(%{jason: entry, mf_exam: family}))
    File.write!(second, inspect(%{jason: entry}))

    assert MedEx.ConsumerCheck.locked_registry_packages!([first, second], ["mf_exam"]) ==
             [{"jason", "1.4.5", "hexpm", checksum}]

    assert {"mf_exam", "0.2.0", "hexpm", checksum} in MedEx.ConsumerCheck.locked_registry_packages!(
             [first],
             []
           )

    changed_family = put_elem(family, 7, String.duplicate("f", 64))
    File.write!(second, inspect(%{mf_exam: changed_family}))

    assert_raise RuntimeError, ~r/Conflicting registry locks for mf_exam 0.2.0/, fn ->
      MedEx.ConsumerCheck.locked_registry_packages!([first, second], [])
    end

    File.write!(second, inspect(%{jason: put_elem(entry, 7, String.duplicate("b", 64))}))

    assert_raise RuntimeError, ~r/Conflicting registry locks for jason 1.4.5/, fn ->
      MedEx.ConsumerCheck.locked_registry_packages!([first, second], ["mf_exam"])
    end
  end

  @tag :tmp_dir
  test "generated quoted lock keys are quiet and nonliteral locks are rejected", %{tmp_dir: root} do
    path = Path.join(root, "mix.lock")
    checksum = String.duplicate("a", 64)
    entry = {:hex, :jason, "1.4.5", checksum, [:mix], [], "hexpm", checksum}
    File.write!(path, ~s(%{"jason": #{inspect(entry)}}))

    assert ExUnit.CaptureIO.capture_io(:stderr, fn ->
             assert MedEx.ConsumerCheck.locked_registry_packages!([path], []) ==
                      [{"jason", "1.4.5", "hexpm", checksum}]
           end) == ""

    File.write!(path, ~S|%{jason: raise("must not execute")}|)

    assert_raise RuntimeError, ~r/Expected literal Mix lock/, fn ->
      MedEx.ConsumerCheck.locked_registry_packages!([path], [])
    end
  end

  test "projected evidence must match the selected artifact, kind and source revision" do
    revision = String.duplicate("a", 40)
    evidence = %{"artifact" => "med_ex", "kind" => "full", "source_revision" => revision}

    assert :ok =
             MedEx.ConsumerCheck.check_projection_identity!(evidence, :med_ex, "full", revision)

    assert_raise RuntimeError, ~r/source revision/, fn ->
      MedEx.ConsumerCheck.check_projection_identity!(
        evidence,
        :med_ex,
        "full",
        String.duplicate("b", 40)
      )
    end

    assert_raise RuntimeError, ~r/projection identity/, fn ->
      MedEx.ConsumerCheck.check_projection_identity!(evidence, :med_ex_opus, "full", revision)
    end

    assert_raise RuntimeError, ~r/projection identity/, fn ->
      MedEx.ConsumerCheck.check_projection_identity!(evidence, :med_ex, "live", revision)
    end
  end

  test "normalizes Hex requirements without losing identity or constraints" do
    properties = [
      {"app", "med_ex"},
      {"name", "med_ex"},
      {"optional", false},
      {"repository", "hexpm"},
      {"requirement", "~> 0.6.0"}
    ]

    expected = %{"med_ex" => Map.new(properties)}

    assert %{} == MedEx.ConsumerCheck.normalize_requirements!([])

    assert expected ==
             MedEx.ConsumerCheck.normalize_requirements!([properties])

    assert expected ==
             MedEx.ConsumerCheck.normalize_requirements!([{"med_ex", properties}])

    assert_raise RuntimeError, ~r/Duplicate Hex requirement/, fn ->
      MedEx.ConsumerCheck.normalize_requirements!([properties, properties])
    end

    assert_raise RuntimeError, ~r/Hex requirement name mismatch/, fn ->
      MedEx.ConsumerCheck.normalize_requirements!([{"wrong", properties}])
    end
  end

  test "Opus packages must contain every input needed for the native build" do
    required = ~w(mix.exs lib/med_ex/opus/provider.ex Makefile
                  c_src/opus_encoder.c c_src/build_native.sh c_src/vendor/SHA256SUMS)
    files = Enum.map(required, &{&1, "fixture bytes"})
    assert :ok = MedEx.ConsumerCheck.verify_package_files!(:med_ex_opus, files)

    for missing <- required -- ["mix.exs"] do
      assert_raise RuntimeError, ~r/Opus build input missing/, fn ->
        MedEx.ConsumerCheck.verify_package_files!(
          :med_ex_opus,
          List.keydelete(files, missing, 0)
        )
      end
    end
  end

  test "only the base archive may ship the standalone owner's Mix project and tests" do
    example = "examples/standalone_owner"

    files =
      for path <- ~w(mix.exs test/owner_test.exs test/root_owner_test.exs test/test_helper.exs),
          do: {Path.join(example, path), "fixture bytes"}

    root = [{"mix.exs", "fixture bytes"}]
    assert :ok = MedEx.ConsumerCheck.verify_package_files!(:med_ex, root ++ files)

    for path <- [
          "test/host_test.exs",
          "examples/other/mix.exs",
          example <> "/test/deps/local.ex",
          example <> "/test/nested/mix.exs"
        ] do
      assert_raise RuntimeError, ~r/Unexpected source or working file/, fn ->
        MedEx.ConsumerCheck.verify_package_files!(:med_ex, [{path, ""} | root])
      end
    end

    assert_raise RuntimeError, ~r/Unexpected source or working file/, fn ->
      MedEx.ConsumerCheck.verify_package_files!(:med_ex_opus, root ++ files)
    end
  end

  @tag :tmp_dir
  test "native source and build recipe changes invalidate path qualification", %{tmp_dir: root} do
    on_exit(fn -> File.rm_rf!(root) end)
    files = ~w(Makefile c_src/opus_encoder.c c_src/build_native.sh c_src/vendor/SHA256SUMS)

    for relative <- files do
      file = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "original")
    end

    original = MedEx.ConsumerCheck.path_fingerprint(root)

    for relative <- files do
      file = Path.join(root, relative)
      File.write!(file, "changed")
      refute MedEx.ConsumerCheck.path_fingerprint(root) == original
      File.write!(file, "original")
    end
  end

  @tag :tmp_dir
  test "prepared verification checks the report, source bytes and executable bits", %{
    tmp_dir: root
  } do
    files = [
      {"mix.exs", "project\n", 0},
      {"package.json", "{}\n", 0},
      {"script", "#!/bin/sh\n", 0o100},
      {"verification.json", "{}\n", 0}
    ]

    for {path, bytes, executable} <- files do
      File.write!(Path.join(root, path), bytes)
      File.chmod!(Path.join(root, path), 0o644 + executable)
    end

    entries =
      Enum.map(files, fn {path, bytes, executable} ->
        %{
          "path" => path,
          "sha256" => digest(bytes),
          "size" => byte_size(bytes),
          "executable" => executable != 0
        }
      end)

    File.mkdir!(Path.join(root, "empty"))
    expected = %{"entries" => entries, "empty_dirs" => ["empty"]}

    assert :ok = MedEx.ConsumerCheck.verify_prepared_tree!(root, expected)
    File.mkdir!(Path.join(root, "unexpected"))

    assert_raise RuntimeError, ~r/prepared project integrity/, fn ->
      MedEx.ConsumerCheck.verify_prepared_tree!(root, expected)
    end

    File.rmdir!(Path.join(root, "unexpected"))
    File.chmod!(Path.join(root, "script"), 0o644)

    assert_raise RuntimeError, ~r/prepared project integrity/, fn ->
      MedEx.ConsumerCheck.verify_prepared_tree!(root, expected)
    end

    File.chmod!(Path.join(root, "script"), 0o744)
    File.write!(Path.join(root, "package.json"), "{\"changed\":true}\n")

    assert_raise RuntimeError, ~r/prepared project integrity/, fn ->
      MedEx.ConsumerCheck.verify_prepared_tree!(root, expected)
    end
  end

  @tag :tmp_dir
  test "tracked verification uses exact tree paths, blobs and Git executable modes", %{
    tmp_dir: root
  } do
    checkout = Path.join(root, "checkout")
    prepared = Path.join(root, "prepared")
    File.mkdir!(checkout)
    File.mkdir!(prepared)
    git!(checkout, ["init", "-q"])
    git!(checkout, ["config", "core.fileMode", "true"])
    git!(checkout, ["config", "core.autocrlf", "false"])

    for directory <- [checkout, prepared] do
      File.write!(Path.join(directory, ".formatter.exs"), "[]\n")
      File.write!(Path.join(directory, "package.json"), "{}\n")
      File.mkdir!(Path.join(directory, "test"))
      script = Path.join(directory, "test/probe\t.sh")
      File.write!(script, "#!/bin/sh\n")
      File.chmod!(script, 0o744)
    end

    git!(checkout, ["add", "-f", "."])
    commit!(checkout, "Original tracking message")
    tracked = tree(checkout, "HEAD")
    commit!(checkout, "Different commit with the same tree")

    assert tree(checkout, "HEAD") == tracked
    assert :ok = MedEx.ConsumerCheck.verify_tracked_tree!(prepared, tracked)

    script = Path.join(prepared, "test/probe\t.sh")
    File.chmod!(script, 0o644)

    assert_raise RuntimeError, ~r/Tracked projection tree/, fn ->
      MedEx.ConsumerCheck.verify_tracked_tree!(prepared, tracked)
    end

    File.chmod!(script, 0o744)
    File.write!(Path.join(prepared, "package.json"), "{\"changed\":true}\n")

    assert_raise RuntimeError, ~r/Tracked projection tree/, fn ->
      MedEx.ConsumerCheck.verify_tracked_tree!(prepared, tracked)
    end

    File.write!(Path.join(prepared, "package.json"), "{}\n")
    File.write!(Path.join(prepared, "extra"), "extra\n")

    assert_raise RuntimeError, ~r/Tracked projection tree/, fn ->
      MedEx.ConsumerCheck.verify_tracked_tree!(prepared, tracked)
    end
  end

  defp tree(checkout, revision),
    do: git!(checkout, ["ls-tree", "-r", "-z", "--full-tree", revision])

  defp commit!(checkout, message) do
    git!(checkout, [
      "-c",
      "user.name=MedEx Test",
      "-c",
      "user.email=test@example.test",
      "commit",
      "-q",
      "--no-gpg-sign",
      "--allow-empty",
      "-m",
      message
    ])
  end

  defp git!(checkout, args) do
    {output, status} = System.cmd("git", args, cd: checkout, stderr_to_stdout: true)
    assert status == 0, output
    output
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
