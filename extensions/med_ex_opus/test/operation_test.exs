defmodule MedEx.Opus.OperationTest do
  use ExUnit.Case, async: true
  alias MedEx.Opus.Operation
  @max 0xFFFFFFFFFFFFFFFF

  test "admission is constant state past the removed 100k limit" do
    assert Enum.reduce(1..100_010, 0, fn id, last ->
             assert {:ok, ^id} = Operation.admit(last, false, id)
             id
           end) == 100_010
  end

  test "busy, reused and skipped IDs do not consume the next operation" do
    assert {:error, :busy} = Operation.admit(19, true, 20)
    assert {:error, :invalid_operation_id} = Operation.admit(19, false, 19)
    assert {:error, :invalid_operation_id} = Operation.admit(19, false, 21)
    assert {:ok, 20} = Operation.admit(19, false, 20)
  end

  test "final u64 operation succeeds once and exhaustion retires without wrap" do
    assert {:ok, @max} = Operation.admit(@max - 1, false, @max)
    assert {:error, :busy} = Operation.admit(@max, true, 1)
    assert {:retire, :operation_id_exhausted} = Operation.admit(@max, false, 1)
  end
end
