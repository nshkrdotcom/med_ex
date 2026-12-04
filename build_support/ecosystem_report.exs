Code.require_file("qualification_receipt.exs", __DIR__)
Code.require_file("release_inputs.exs", __DIR__)
Code.require_file("qualification_scope.exs", __DIR__)

defmodule MedEx.Build.EcosystemReport do
  @moduledoc false
  alias MedEx.Build.{QualificationReceipt, QualificationScope, ReleaseInputs}

  def write!(evidence) do
    evidence = Path.expand(evidence)

    %{"mode" => "full", "options" => options} =
      Path.join(evidence, "runner-options.json") |> File.read!() |> JSON.decode!()

    root = Path.expand(options["repos"] || "../..", __DIR__)
    commands = Path.join(evidence, "command-plan.json") |> File.read!() |> JSON.decode!()

    receipts =
      for %{"id" => id} <- commands, id != "ecosystem-report", into: %{} do
        path = Path.join(evidence, id <> ".receipt.json")
        %{"payload" => payload} = path |> File.read!() |> JSON.decode!()
        files = Map.new(payload["files"], fn {file, _} -> {file, file} end)

        {:ok, %{"cleanup" => "complete"}} =
          QualificationReceipt.read(path, payload["input"], files)

        {id, ReleaseInputs.file_digest!(path)}
      end

    sources = Map.new(~w(med_ex med_fabric), &final_source!(&1, root, evidence, options))

    archive_inputs =
      ReleaseInputs.external!(
        Enum.map(options, fn {key, value} ->
          {String.to_atom(key), value}
        end)
      )

    report = %{
      schema: "medfabric.ecosystem_verdict.v1",
      mode: "full",
      verdict: "passed",
      coverage: %{
        power_loss: %{
          status: "NOT RUN",
          gate: "sdk-power-loss",
          scope: "Separate disposable VM proof; excluded from this software verdict"
        }
      },
      storage_revision: 4,
      api_revision: 3,
      sources: sources,
      dependencies: receipts,
      archive_inputs_sha256: QualificationReceipt.fingerprint(archive_inputs)
    }

    path = Path.join(evidence, "ecosystem-verdict.pending.json")
    File.write!(path <> ".new", [JSON.encode_to_iodata!(report), "\n"], [:sync])
    File.rename!(path <> ".new", path)
    IO.puts("Prepared exact-source six-package integration verdict: " <> path)
  end

  defp final_source!(repository, root, evidence, options) do
    checkout = Path.join(root, repository)
    matrix_path = Path.join(checkout, "build_support/release_matrix.json")
    matrix = matrix_path |> File.read!() |> JSON.decode!()

    unless String.trim(QualificationReceipt.git!(checkout, ["status", "--porcelain"])) == "",
      do: raise("Final source changed: #{repository}")

    head = checkout |> QualificationReceipt.git!(["rev-parse", "HEAD"]) |> String.trim()
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    preflight = Path.join(evidence, "final-preflight-#{repository}-#{token}")

    flags =
      for key <- ~w(volume enospc_root turnserver),
          value = options[key],
          value,
          arg <- ["--" <> String.replace(key, "_", "-"), value],
          do: arg

    {log, code} =
      System.cmd(
        "python3",
        [
          Path.join(checkout, "build_support/host_inputs.py"),
          "preflight",
          "--repo",
          repository,
          "--root",
          checkout,
          "--all",
          "--evidence",
          preflight
        ] ++ flags,
        stderr_to_stdout: true
      )

    File.write!(preflight <> ".log", log, [:sync])
    unless code == 0, do: raise("Exact-head final preflight failed: #{preflight}.log")
    report = Path.join(preflight, "host-preflight.json") |> File.read!() |> JSON.decode!()
    scope = QualificationScope.release(matrix, repository, nil, true)

    verify_preflight!(report, repository, head, matrix_path, scope.expected_keys)

    ReleaseInputs.recheck!(report["checks"])

    unless String.trim(QualificationReceipt.git!(checkout, ["rev-parse", "HEAD"])) == head and
             String.trim(QualificationReceipt.git!(checkout, ["status", "--porcelain"])) == "",
           do: raise("Source drifted during final preflight: #{repository}")

    {repository,
     %{
       revision: head,
       preflight_sha256: ReleaseInputs.file_digest!(Path.join(preflight, "host-preflight.json"))
     }}
  end

  defp verify_preflight!(report, repository, head, matrix_path, expected_keys) do
    unless report["status"] == "ready" and report["commit"] == head and
             report["repository"] == repository and
             report["expected_keys"] == expected_keys and
             report["matrix_sha256"] == ReleaseInputs.file_digest!(matrix_path),
           do: raise("Final preflight/source mismatch: #{repository}")
  end
end

case System.argv() do
  [evidence] ->
    MedEx.Build.EcosystemReport.write!(evidence)

  _ ->
    raise "Usage: elixir build_support/ecosystem_report.exs PRIVATE_EVIDENCE"
end
