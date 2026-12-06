defmodule MedEx.Storage.ChangeStampTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.Objects

  test "precise change stamps retain order across the bounded helper batch" do
    dir = Path.join(System.tmp_dir!(), "stamps-" <> Objects.nonce())
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    paths =
      for i <- 1..129 do
        path = Path.join(dir, Integer.to_string(i))
        File.write!(path, Integer.to_string(i))
        path
      end

    assert {:ok, stamps} = Objects.change_stamps(paths)
    assert length(Enum.uniq(stamps)) == 129
    assert {:ok, reversed} = Objects.change_stamps(Enum.reverse(paths))
    assert Enum.reverse(stamps) == reversed
    assert {:ok, []} = Objects.change_stamps([])
    assert {:error, :change_stamp_unavailable} = Objects.change_stamp(Path.join(dir, "missing"))
  end
end
