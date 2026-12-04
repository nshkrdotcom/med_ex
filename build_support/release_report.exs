Code.require_file("release_inputs.exs", __DIR__)
Code.require_file("qualification_scope.exs", __DIR__)

defmodule MedEx.Build.ReleaseReport do
  @moduledoc false
  alias MedEx.Build.{QualificationReceipt, QualificationScope, ReleaseInputs}

  def write!(evidence) do
    root = Path.expand("..", __DIR__)
    evidence = Path.expand(evidence)

    matrix =
      root |> Path.join("build_support/release_matrix.json") |> File.read!() |> JSON.decode!()

    %{"mode" => "release", "options" => options} =
      evidence |> Path.join("runner-options.json") |> File.read!() |> JSON.decode!()

    scope = QualificationScope.release(matrix, "med_ex", options["package"], options["all"])
    selection = %{"all" => options["all"] == true, "package" => options["package"]}
    preflight = ReleaseInputs.preflight!(root, evidence, scope, selection)
    commands = evidence |> Path.join("command-plan.json") |> File.read!() |> JSON.decode!()

    receipts =
      for %{"id" => id} <- commands, id != "release-report", into: %{} do
        path = Path.join(evidence, id <> ".receipt.json")
        %{"payload" => payload, "sha256" => checksum} = path |> File.read!() |> JSON.decode!()

        unless checksum == QualificationReceipt.fingerprint(payload),
          do: raise("Corrupt dependency receipt: #{id}")

        unless payload["details"]["cleanup"] == "complete",
          do: raise("Unknown dependency cleanup: #{id}")

        Enum.each(payload["files"], &verify_output!/1)

        {id, ReleaseInputs.file_digest!(path)}
      end

    report = %{
      schema: "medex.release_verdict.v1",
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
      source_revision: root |> QualificationReceipt.git!(["rev-parse", "HEAD"]) |> String.trim(),
      preflight_sha256: elem(preflight, 0),
      selection: selection,
      expected_keys: scope.expected_keys,
      dependencies: receipts
    }

    path = Path.join(evidence, "release-verdict.pending.json")
    temporary = path <> ".new"
    File.write!(temporary, [JSON.encode_to_iodata!(report), "\n"], [:sync])
    File.rename!(temporary, path)
    IO.puts("Prepared exact-source release verdict: " <> path)
  end

  defp verify_output!({file, digest}) do
    unless ReleaseInputs.file_digest!(file) == digest,
      do: raise("Required dependency output changed: #{file}")
  end
end

case System.argv() do
  [evidence] ->
    MedEx.Build.ReleaseReport.write!(evidence)

  _ ->
    raise ArgumentError, "Usage: elixir build_support/release_report.exs EVIDENCE"
end
