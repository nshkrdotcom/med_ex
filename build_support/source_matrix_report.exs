Code.require_file("qualification_receipt.exs", __DIR__)

defmodule MedEx.Build.SourceMatrixReport do
  @moduledoc false
  alias MedEx.Build.QualificationReceipt, as: Receipt

  def write!(evidence) do
    matrix = Path.join(__DIR__, "release_matrix.json") |> File.read!() |> JSON.decode!()
    ids = get_in(matrix, ["qualification_gates", "gates", "fabric-sources", "prerequisites"])

    proofs =
      for id <- ids, into: %{} do
        path = Path.join(evidence, id <> ".receipt.json")
        %{"payload" => payload} = path |> File.read!() |> JSON.decode!()
        files = Map.new(payload["files"], fn {file, _} -> {file, file} end)
        {:ok, %{"cleanup" => "complete"}} = Receipt.read(path, payload["input"], files)
        {id, Receipt.sha256(File.read!(path))}
      end

    report = %{
      schema: "medfabric.source_matrix.v1",
      status: "passed",
      gates: proofs,
      contexts: ~w(default direct live full prepared registry),
      applications: ~w(exam handheld preview)
    }

    path = Path.join(evidence, "source-matrix.json")
    File.write!(path <> ".new", [JSON.encode_to_iodata!(report), "\n"], [:sync])
    File.rename!(path <> ".new", path)
  end
end

case System.argv() do
  [evidence] -> MedEx.Build.SourceMatrixReport.write!(Path.expand(evidence))
  _ -> raise "Usage: elixir build_support/source_matrix_report.exs PRIVATE_EVIDENCE"
end
