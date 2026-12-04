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

  # A reusable leaf binds verified capability facts, not the report's source
  # commit or unrelated checks. Final verdicts still call preflight!/4.
  def leaf_preflight!(root, evidence, ids) do
    report = evidence |> Path.join("host-preflight.json") |> File.read!() |> JSON.decode!()

    unless report["schema_revision"] == 1 and report["repository"] == "med_ex" and
             report["status"] == "ready" and report["qualification_receipt"] == false,
           do: raise("Reusable release leaf requires successful host preflight")

    checks = Map.new(report["checks"], &{&1["id"], &1})

    facts =
      Enum.map(ids, fn id ->
        check = Map.fetch!(checks, id)
        unless check["status"] == "ready", do: raise("Host check is not ready: #{id}")
        measured = Map.fetch!(check, "measured")
        recheck!(measured)
        {id, stable_fact(measured)}
      end)

    {File.read!(Path.join(root, ".tool-versions")), facts}
  end

  # Free capacity is checked again on every invocation; its changing quantity
  # is not an input artifact. Required fixture identity remains part of facts.
  defp stable_fact(value) when is_map(value) do
    value
    |> Map.drop(~w(available_bytes available_inodes))
    |> Map.new(fn {key, item} -> {key, stable_fact(item)} end)
  end

  defp stable_fact(value) when is_list(value), do: Enum.map(value, &stable_fact/1)
  defp stable_fact(value), do: value

  def selected_external!(opts, names) do
    for key <- [:artifacts, :expectations, :released], path = opts[key], path do
      document = path |> File.read!() |> JSON.decode!()
      packages = Map.take(document["packages"] || %{}, names)
      directory = Path.dirname(Path.expand(path))

      identities =
        for {name, entry} <- Enum.sort(packages) do
          files =
            for field <- ~w(archive prepared_release released_lock),
                value = entry[field],
                value do
              file = Path.expand(value, directory)
              digest = file_digest!(file)

              if field == "archive" and digest != entry["sha256"],
                do: raise("Archive checksum changed for #{name}")

              {field, file, digest}
            end

          {name, entry, files}
        end

      {key, identities}
    end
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

  defp external_files!(:expectations, _path, _document), do: []
  defp external_files!(_key, path, _document), do: manifest_files!(path)

  def manifest_files!(path) do
    document = path |> File.read!() |> JSON.decode!()
    directory = Path.dirname(Path.expand(path))

    document["packages"]
    |> Enum.flat_map(fn {name, entry} ->
      archive = Path.expand(Map.fetch!(entry, "archive"), directory)
      digest = file_digest!(archive)
      unless digest == entry["sha256"], do: raise("Archive checksum changed for #{name}")

      for key <- ~w(archive prepared_release released_lock),
          value = entry[key],
          value do
        file = Path.expand(value, directory)
        {file, file_digest!(file)}
      end
    end)
    |> Enum.sort()
  end

  def native_payload! do
    case System.cmd("python3", [Path.join(__DIR__, "host_inputs.py"), "srtp-input"],
           stderr_to_stdout: true
         ) do
      {identity, 0} -> JSON.decode!(identity)
      {message, _} -> raise String.trim(message)
    end
  end

  def file_digest!(path) do
    unless File.lstat!(path).type == :regular, do: raise("Expected regular proof input: #{path}")
    path |> File.read!() |> Receipt.sha256()
  end
end
