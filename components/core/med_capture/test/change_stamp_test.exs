defmodule MedEx.Storage.ChangeStampTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.Objects

  test "a same-inode, same-size rewrite invalidates the precise stamp" do
    path = Path.join(System.tmp_dir!(), "stamp-rewrite-" <> Objects.nonce())
    on_exit(fn -> File.rm(path) end)
    File.write!(path, "before")
    previous = File.stat!(path)
    assert {:ok, stamp} = Objects.change_stamp(path)

    File.write!(path, "after!")
    current = File.stat!(path)
    assert {current.inode, current.size} == {previous.inode, previous.size}
    assert {:ok, changed} = Objects.change_stamp(path)
    refute stamp == changed
  end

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
    missing = Path.join(dir, "missing")
    assert {:error, :change_stamp_unavailable} = Objects.change_stamp(missing)

    assert {:error, :change_stamp_unavailable} =
             Objects.change_stamps(Enum.take(paths, 128) ++ [missing])
  end
end
