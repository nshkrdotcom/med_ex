Code.require_file("qualification_receipt.exs", __DIR__)

defmodule MedEx.Build.QualificationScope do
  @moduledoc false
  alias MedEx.Build.QualificationReceipt, as: Receipt
  @profiles [:base, :opus, :rtc, :both]

  # Release closure comes from the same matrix as host preflight. The owning
  # launcher validates flags before probing dependencies or resolving siblings.
  def release(matrix, repository, package, all?) do
    catalog = Map.new(matrix["packages"], &{&1["name"], &1})
    family = ~w(med_ex med_ex_opus med_ex_rtc mf_exam mf_handheld mf_preview)

    unless repository in ["med_ex", "med_fabric"] and
             Enum.sort(Map.keys(catalog)) == Enum.sort(family) and
             length(matrix["packages"]) == 6,
           do: raise(ArgumentError, "Invalid release repository or six-package catalog")

    owned = for p <- matrix["packages"], p["repository"] == repository, do: p["name"]

    unless not is_nil(package) != (all? == true),
      do: raise(ArgumentError, "Select exactly one of --package and --all")

    unless is_nil(package) or package in owned,
      do: raise(ArgumentError, "Package does not belong to #{repository}")

    selected =
      cond do
        all? == true and repository == "med_fabric" -> Enum.map(matrix["packages"], & &1["name"])
        all? -> owned
        true -> [package]
      end

    closure = release_closure(selected, catalog, MapSet.new()) |> MapSet.to_list() |> Enum.sort()
    host = matrix["qualification_host"]
    stages = Enum.flat_map(selected, &Map.fetch!(host["packages"], &1)) |> Enum.uniq()

    stages =
      if all? == true and repository == "med_fabric",
        do: stages ++ host["integrated_stages"],
        else: stages

    unless Enum.all?(stages, &Map.has_key?(host["stages"], &1)),
      do: raise(ArgumentError, "Selected release stage has no host declaration")

    inputs = Enum.flat_map(stages, &host["stages"][&1]["inputs"])

    inputs =
      inputs ++ Enum.flat_map(closure -- selected, &Map.get(host["runtime_inputs"], &1, []))

    inputs = Enum.reduce(inputs, [], &release_input(&1, host["inputs"], &2, []))
    %{packages: selected, expected_keys: closure, stages: stages, inputs: inputs}
  end

  defp release_input(name, catalog, ordered, stack) do
    if name in stack, do: raise(ArgumentError, "Cyclic host-input declarations")
    declaration = Map.fetch!(catalog, name)

    ordered =
      Enum.reduce(
        Map.get(declaration, "requires", []),
        ordered,
        &release_input(&1, catalog, &2, [name | stack])
      )

    if name in ordered, do: ordered, else: ordered ++ [name]
  end

  defp release_closure([], _catalog, visited), do: visited

  defp release_closure([name | rest], catalog, visited) do
    if MapSet.member?(visited, name) do
      release_closure(rest, catalog, visited)
    else
      release_closure(
        Map.fetch!(catalog, name)["dependencies"] ++ rest,
        catalog,
        MapSet.put(visited, name)
      )
    end
  end

  def changed(root, base) do
    changed = Receipt.git!(root, ["diff", "--name-only", "-z", "--no-renames", base, "--"])
    untracked = Receipt.git!(root, ["ls-files", "-z", "--others", "--exclude-standard"])

    (String.split(changed, <<0>>, trim: true) ++ String.split(untracked, <<0>>, trim: true))
    |> Enum.uniq()
    |> Enum.sort()
  end

  def medex(paths) do
    Enum.reduce(
      paths,
      %{profiles: [], architecture: false, packaging: false, docs: false},
      fn path, acc ->
        {profiles, architecture, packaging, docs} = classify(path)

        %{
          profiles: Enum.filter(@profiles, &(&1 in acc.profiles or &1 in profiles)),
          architecture: acc.architecture or architecture,
          packaging: acc.packaging or packaging,
          docs: acc.docs or docs
        }
      end
    )
  end

  defp classify("guides/" <> _), do: {[], false, true, true}

  defp classify(path) when path in ["README.md", "CHANGELOG.md", "LICENSE"],
    do: {[], false, true, true}

  defp classify("extensions/med_ex_opus/" <> file), do: provider([:opus, :both], file)
  defp classify("extensions/med_ex_rtc/" <> file), do: provider([:rtc, :both], file)
  defp classify("core/" <> _), do: {[:base, :both], true, true, false}
  defp classify("priv/" <> _), do: {@profiles, true, true, false}
  defp classify("test/" <> _), do: {@profiles, true, false, false}
  defp classify(_), do: {@profiles, true, true, true}

  defp provider(profiles, file) do
    docs = Path.extname(file) == ".md"

    {if(docs, do: [], else: profiles), false, docs or not String.starts_with?(file, "test/"),
     docs}
  end
end
