defmodule MedEx.Contract do
  @moduledoc "The supported source and acquisition protocol revision."
  @spec api_revision() :: 2
  def api_revision, do: 3
end
