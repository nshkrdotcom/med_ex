defmodule MedEx.Opus.Operation do
  @moduledoc false
  @max 0xFFFFFFFFFFFFFFFF

  # Pure admission transition. A refusal never consumes the next ID.
  def admit(last, true, _) when is_integer(last) and last in 0..@max,
    do: {:error, :busy}

  def admit(@max, false, _), do: {:retire, :operation_id_exhausted}

  def admit(last, false, id)
      when is_integer(last) and last in 0..(@max - 1)//1 and is_integer(id) and id == last + 1,
      do: {:ok, id}

  def admit(_, _, _), do: {:error, :invalid_operation_id}
end
