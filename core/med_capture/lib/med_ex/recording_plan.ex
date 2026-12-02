defmodule MedEx.RecordingPlan do
  @moduledoc """
  Pure recording composition and capacity planning. No process, root authority
  query or filesystem allocation is performed. A plan does not authorize a
  writer: storage recomputes the budget for its actual journal identity.
  """
  alias MedEx.Storage.Preflight

  @options [
    :owner,
    :fence,
    :stream,
    :artifact_dir,
    :limits,
    :predecessor,
    :root_owner,
    :terminal_only,
    :admit_by,
    :wait_until
  ]

  @spec preflight(term()) :: {:ok, map()} | {:error, term()}
  def preflight(opts) do
    if valid_options?(opts), do: Preflight.run(opts), else: {:error, :invalid_options}
  end

  @doc false
  def valid_options?(opts) when is_list(opts) do
    Keyword.keyword?(opts) and length(opts) == length(Enum.uniq_by(opts, &elem(&1, 0))) and
      Enum.all?(Keyword.keys(opts), &(&1 in @options))
  end

  def valid_options?(_), do: false
end
