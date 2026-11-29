defmodule MedEx.Wire.Credit do
  @moduledoc """
  Pure bounded credit for an authenticated opaque connection and stream binding.
  A frame or gap costs one operation and its exact encoded bytes. Exact local
  coordinates prove contiguous coverage; only validated durable receipts release
  credit. A gap is alone until its acknowledgment. Retained source bytes remain
  the host's responsibility. Binding includes expected Receipt identity fields.

  After independently validating an authenticated initial receipt/handoff and
  local retained coverage, an owner may initialize this pure value's cursor and
  receipt fields to that proven base. Incoming acknowledgments cannot establish
  an unproven nonzero base themselves.
  """
  alias MedEx.{ContractRules, Receipt}
  @enforce_keys [:binding, :frame_limit, :byte_limit]
  defstruct @enforce_keys ++ [operations: %{}, bytes: 0, cursor: nil, receipt: nil]

  @type operation :: %{
          id: String.t(),
          fingerprint: String.t(),
          bytes: pos_integer(),
          kind: :frame | :gap,
          first_sequence: non_neg_integer(),
          first_sample: non_neg_integer(),
          sequence: non_neg_integer(),
          sample: non_neg_integer()
        }
  @type t :: %__MODULE__{
          binding: map() | nil,
          frame_limit: pos_integer(),
          byte_limit: pos_integer(),
          operations: %{String.t() => operation()},
          bytes: non_neg_integer(),
          cursor: nil | {non_neg_integer(), non_neg_integer()},
          receipt: nil | Receipt.t()
        }
  @max 0xFFFFFFFFFFFFFFFF

  def new(binding, frame_limit \\ 32, byte_limit \\ 262_144)

  def new(binding, slots, bytes)
      when is_map(binding) and map_size(binding) > 0 and
             is_integer(slots) and slots in 1..64 and is_integer(bytes) and bytes in 1..262_144,
      do: {:ok, %__MODULE__{binding: binding, frame_limit: slots, byte_limit: bytes}}

  def new(_, _, _), do: {:error, :invalid_credit}

  def reserve(%__MODULE__{binding: expected} = ledger, expected, operation)
      when is_map(expected) do
    with :ok <- valid_operation(operation) do
      case Map.fetch(ledger.operations, operation.id) do
        {:ok, ^operation} -> {:ok, ledger, :duplicate}
        {:ok, _} -> {:error, :conflicting_operation}
        :error -> reserve_new(ledger, operation)
      end
    end
  end

  def reserve(%__MODULE__{}, _, _), do: {:error, :stale_binding}
  def reserve(_, _, _), do: {:error, :invalid_credit}

  defp reserve_new(ledger, op) do
    outstanding = ordered(ledger.operations)
    last = List.last(outstanding)
    expected = if last, do: ending(last), else: ledger.cursor

    cond do
      op.kind == :gap and outstanding != [] ->
        {:error, :gap_requires_empty_credit}

      Enum.any?(outstanding, &(&1.kind == :gap)) ->
        {:error, :gap_pending}

      not contiguous?(op, expected) ->
        {:error, :noncontiguous_operation}

      not available?(ledger, op) ->
        {:error, :credit_exhausted}

      true ->
        {:ok,
         %{
           ledger
           | operations: Map.put(ledger.operations, op.id, op),
             bytes: ledger.bytes + op.bytes,
             cursor: ledger.cursor || beginning(op)
         }, :new}
    end
  end

  defp contiguous?(_operation, nil), do: true
  defp contiguous?(operation, expected), do: beginning(operation) == expected

  defp available?(ledger, operation) do
    map_size(ledger.operations) < ledger.frame_limit and
      ledger.bytes + operation.bytes <= ledger.byte_limit
  end

  def lookup(%__MODULE__{binding: expected} = ledger, expected, id)
      when is_map(expected) and is_binary(id) do
    case Map.fetch(ledger.operations, id) do
      {:ok, operation} -> {:ok, operation}
      :error -> {:error, :unknown_operation}
    end
  end

  def lookup(%__MODULE__{}, _, _), do: {:error, :stale_binding}
  def lookup(_, _, _), do: {:error, :invalid_credit}

  def acknowledge(%__MODULE__{binding: expected} = ledger, expected, receipt)
      when is_map(expected) do
    with {:ok, receipt} <- Receipt.parse(receipt),
         :ok <- Receipt.validate_identity(receipt, expected),
         :ok <- progression(ledger.receipt, receipt) do
      point = {receipt.durable_sequence, receipt.durable_sample}

      {released, retained} =
        Enum.split_while(ordered(ledger.operations), fn op ->
          op.sequence <= receipt.durable_sequence and op.sample <= receipt.durable_sample
        end)

      actual = if released == [], do: ledger.cursor, else: ending(List.last(released))

      if actual == point or (is_nil(actual) and point == {0, 0}) do
        freed = Enum.reduce(released, 0, &(&1.bytes + &2))

        {:ok,
         %{
           ledger
           | operations: Map.new(retained, &{&1.id, &1}),
             bytes: ledger.bytes - freed,
             cursor: point,
             receipt: receipt
         }, Enum.map(released, & &1.id)}
      else
        {:error, :unproven_local_coverage}
      end
    end
  end

  def acknowledge(%__MODULE__{}, _, _), do: {:error, :stale_binding}
  def acknowledge(_, _, _), do: {:error, :invalid_credit}
  defp progression(nil, _), do: :ok
  defp progression(old, receipt), do: Receipt.observe(old, receipt)

  def refuse(%__MODULE__{binding: expected} = ledger, expected, id, fingerprint)
      when is_map(expected) do
    case Map.fetch(ledger.operations, id) do
      {:ok, %{fingerprint: ^fingerprint} = op} ->
        if List.last(ordered(ledger.operations)) == op do
          {:ok,
           %{
             ledger
             | operations: Map.delete(ledger.operations, id),
               bytes: ledger.bytes - op.bytes
           }}
        else
          {:error, :dependent_operation}
        end

      {:ok, _} ->
        {:error, :conflicting_operation}

      :error ->
        {:ok, ledger}
    end
  end

  def refuse(%__MODULE__{}, _, _, _), do: {:error, :stale_binding}
  def refuse(_, _, _, _), do: {:error, :invalid_credit}

  def invalidate(%__MODULE__{} = ledger),
    do: %{ledger | binding: nil, operations: %{}, bytes: 0, cursor: nil, receipt: nil}

  def stats(%__MODULE__{} = ledger),
    do: %{
      outstanding_frames: map_size(ledger.operations),
      outstanding_bytes: ledger.bytes,
      available_frames: ledger.frame_limit - map_size(ledger.operations),
      available_bytes: ledger.byte_limit - ledger.bytes
    }

  defp valid_operation(
         %{
           id: id,
           fingerprint: fingerprint,
           bytes: bytes,
           kind: kind,
           first_sequence: first,
           first_sample: sample,
           sequence: next,
           sample: stop
         } = op
       )
       when map_size(op) == 8 do
    if operation_id?(id) and ContractRules.digest?(fingerprint) and is_integer(bytes) and
         bytes in 1..262_144 and advances?(kind, {first, sample}, {next, stop}),
       do: :ok,
       else: {:error, :invalid_operation}
  end

  defp valid_operation(_), do: {:error, :invalid_operation}

  defp operation_id?(id) do
    ContractRules.id?(id) and byte_size(id) <= 96 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id)
  end

  defp advances?(kind, {first, sample}, {next, stop}) do
    Enum.all?([first, sample, next, stop], &ContractRules.uint?(&1, @max)) and
      stop > sample and advances_sequence?(kind, first, next)
  end

  defp advances_sequence?(:frame, first, next), do: next == first + 1
  defp advances_sequence?(:gap, first, next), do: next >= first
  defp advances_sequence?(_, _, _), do: false

  defp beginning(op), do: {op.first_sequence, op.first_sample}
  defp ending(op), do: {op.sequence, op.sample}
  defp ordered(operations), do: operations |> Map.values() |> Enum.sort_by(&beginning/1)
end
