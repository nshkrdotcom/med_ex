Code.require_file("qualification_receipt.exs", __DIR__)

defmodule MedEx.Build.ReleaseInputs do
  @moduledoc false
  alias MedEx.Build.QualificationReceipt, as: Receipt

  def preflight!(root, evidence, scope, selection) do
    path = Path.join(evidence, "host-preflight.json")
    bytes = File.read!(path)
    report = JSON.decode!(bytes)
    head = root |> Receipt.git!(["rev-parse", "HEAD"]) |> String.trim()
    matrix = Path.join(root, "build_support/release_matrix.json")

    unless preflight_matches?(report, head, matrix, scope, selection) and
             preflight_checks_ready?(report["checks"], scope.inputs),
           do:
             raise("Release requires current successful preflight for its exact selected inputs")

    unless String.trim(Receipt.git!(root, ["status", "--porcelain"])) == "",
      do: raise("Release source changed after its committed preflight")

    recheck!(report["checks"])
    {Receipt.sha256(bytes), report["selection"], scope.expected_keys}
  end

  defp preflight_matches?(report, head, matrix, scope, selection) do
    report["schema_revision"] == 1 and report["repository"] == "med_ex" and
      report["commit"] == head and report["selection"] == selection and
      report["expected_keys"] == scope.expected_keys and report["stages"] == scope.stages and
      report["matrix_sha256"] == file_digest!(matrix) and
      report["status"] == "ready" and report["qualification_receipt"] == false
  end

  defp preflight_checks_ready?(checks, inputs) do
    is_list(checks) and Enum.map(checks, & &1["id"]) == inputs and
      Enum.all?(checks, &(&1["status"] == "ready"))
  end

  # Rehash the canonical object used by each functional host probe. In
  # particular an override path, decoder or linked library cannot reuse stale
  # readiness after replacement. The report contains no credentials.
  def recheck!(%{"path" => path, "sha256" => digest} = value) do
    unless file_digest!(path) == digest, do: raise("Recorded host input changed: #{path}")
    Enum.each(value, fn {_key, item} -> recheck!(item) end)
  end

  def recheck!(value) when is_map(value),
    do: Enum.each(value, fn {_key, item} -> recheck!(item) end)

  def recheck!(value) when is_list(value), do: Enum.each(value, &recheck!/1)
  def recheck!(_), do: :ok

  def external!(opts) do
    for key <- [:artifacts, :expectations, :released], path = opts[key], path do
      document = path |> File.read!() |> JSON.decode!()
      files = external_files!(key, path, document)
      {key, Path.expand(path), file_digest!(path), files, document}
    end
  end

  defp external_files!(:expectations, _path, document) do
    for {_name, entry} <- document["packages"],
        key <- ~w(public_key signature),
        value = entry[key],
        value do
      trust_input_digest!(value)
    end
  end

  defp external_files!(_key, path, _document), do: manifest_files!(path)

  defp trust_input_digest!(value) do
    unless Path.type(value) == :absolute,
      do: raise("Released trust inputs must use absolute paths")

    {value, file_digest!(value)}
  end

  def manifest_files!(path) do
    document = path |> File.read!() |> JSON.decode!()
    directory = Path.dirname(Path.expand(path))

    document["packages"]
    |> Enum.flat_map(fn {name, entry} ->
      archive = Path.expand(Map.fetch!(entry, "archive"), directory)
      digest = file_digest!(archive)
      unless digest == entry["sha256"], do: raise("Archive checksum changed for #{name}")

      for key <- ~w(archive prepared_release released_lock release_evidence),
          value = entry[key],
          value do
        file = Path.expand(value, directory)
        {file, file_digest!(file)}
      end
    end)
    |> Enum.sort()
  end

  def native_payload! do
    path =
      System.get_env("MED_EX_SRTP_PREBUILT_EXPECTATIONS") ||
        raise("Supply independently frozen MED_EX_SRTP_PREBUILT_EXPECTATIONS")

    proof = path |> File.read!() |> JSON.decode!()
    archive = Path.expand(proof["archive"], Path.dirname(path))
    digest = file_digest!(archive)
    unless digest == proof["sha256"], do: raise("Frozen native payload changed")
    {Path.expand(path), file_digest!(path), archive, digest}
  end

  def file_digest!(path) do
    unless File.lstat!(path).type == :regular, do: raise("Expected regular proof input: #{path}")
    path |> File.read!() |> Receipt.sha256()
  end
end
