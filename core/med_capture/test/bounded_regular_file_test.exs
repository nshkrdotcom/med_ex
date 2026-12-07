defmodule MedEx.BoundedRegularFileTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.{File, Objects, RootAuthority}

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "med_ex_bounded_file_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    Elixir.File.mkdir_p!(dir)
    Elixir.File.chmod!(dir, 0o700)
    on_exit(fn -> Elixir.File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "reads regular files up to the exact byte limit and rejects 0-byte, oversized, missing, directory and symlink targets",
       %{dir: dir} do
    exact = Path.join(dir, "exact.bin")
    Elixir.File.write!(exact, "12345")
    assert {:ok, "12345", stamp} = File.read_bounded_regular_file(exact, 5)
    assert stamp.type == :regular and stamp.size == 5 and is_integer(stamp.mtime)

    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(exact, 4)

    empty = Path.join(dir, "empty.bin")
    Elixir.File.write!(empty, "")
    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(empty, 5)

    link = Path.join(dir, "link.bin")
    Elixir.File.ln_s!(exact, link)
    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(link, 5)

    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(dir, 5)

    assert {:error, :invalid_regular_file} =
             File.read_bounded_regular_file(Path.join(dir, "missing"), 5)

    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(exact, 0)
    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(:bad, 5)

    unreadable = Path.join(dir, "unreadable.bin")
    Elixir.File.write!(unreadable, "12345")
    Elixir.File.chmod!(unreadable, 0o000)
    on_exit(fn -> Elixir.File.chmod(unreadable, 0o600) end)

    if match?({:ok, %{uid: uid}} when uid != 0, Elixir.File.stat("/proc/self")) do
      assert {:error, {:read_failed, :eacces}} = File.read_bounded_regular_file(unreadable, 5)
    end
  end

  test "rejects replacement before open, replacement after read, replacement followed by restoration, growth and truncation",
       %{dir: dir} do
    path = Path.join(dir, "target.bin")
    alt = Path.join(dir, "alt.bin")

    # 1. Replacement between initial lstat and open (detected by pre-read fstat).
    Elixir.File.write!(path, "abcde")
    Elixir.File.write!(alt, "vwxyz")

    assert {:error, :invalid_regular_file} =
             Objects.read_bounded_regular_file(path, 16, fn
               :after_initial_lstat -> Elixir.File.rename!(alt, path)
               _ -> :ok
             end)

    # 2. Replacement between read and final lstat.
    Elixir.File.write!(path, "abcde")
    Elixir.File.write!(alt, "abcde")

    assert {:error, :invalid_regular_file} =
             Objects.read_bounded_regular_file(path, 16, fn
               :before_final_lstat -> Elixir.File.rename!(alt, path)
               _ -> :ok
             end)

    # 3. Replacement followed by restoration with identical bytes (new inode/ctime).
    Elixir.File.write!(path, "abcde")

    assert {:error, :invalid_regular_file} =
             Objects.read_bounded_regular_file(path, 16, fn
               :before_final_lstat ->
                 Elixir.File.write!(alt, "other")
                 Elixir.File.rename!(alt, path)
                 restored = Path.join(dir, "restored.bin")
                 Elixir.File.write!(restored, "abcde")
                 Elixir.File.rename!(restored, path)

               _ ->
                 :ok
             end)

    # 4. In-place growth before read (size+1 read and post-read fstat reject).
    Elixir.File.write!(path, "abcde")

    assert {:error, :invalid_regular_file} =
             Objects.read_bounded_regular_file(path, 16, fn
               :before_read ->
                 {:ok, fd} = :file.open(String.to_charlist(path), [:raw, :binary, :append])
                 :ok = :file.write(fd, "!")
                 :ok = :file.close(fd)

               _ ->
                 :ok
             end)

    # 5. In-place truncation before read.
    Elixir.File.write!(path, "abcde")

    assert {:error, :invalid_regular_file} =
             Objects.read_bounded_regular_file(path, 16, fn
               :before_read ->
                 {:ok, fd} = :file.open(String.to_charlist(path), [:raw, :binary, :write])
                 :ok = :file.write(fd, "ab")
                 :ok = :file.close(fd)

               _ ->
                 :ok
             end)
  end

  test "descriptor I/O refusal is not a file identity contradiction", %{dir: dir} do
    path = Path.join(dir, "target.bin")
    Elixir.File.write!(path, "abcde")

    for point <- [:before_fstat_before, :before_read, :before_final_lstat] do
      assert {:error, {:read_failed, :eio}} =
               Objects.read_bounded_regular_file(path, 16, fn
                 ^point -> {:error, :eio}
                 _ -> :ok
               end)

      assert {:ok, "abcde", _} = File.read_bounded_regular_file(path, 16)
    end

    assert {:error, :invalid_regular_file} = File.read_bounded_regular_file(path, 4)
  end

  test "storage accepts native binary path names on Linux", %{dir: root} do
    dir = Path.join(root, <<"dir", 255>>)
    path = Path.join(dir, <<"file", 255>>)
    Elixir.File.mkdir!(dir)
    Elixir.File.write!(path, "abc")
    assert :ok = File.sync_directory(dir)
    assert {:ok, "abc", _} = File.read_bounded_regular_file(path, 3)
    # File.rm_rf/1 cannot enumerate names that are not UTF-8 on every OTP build.
    Elixir.File.rm!(path)
    Elixir.File.rmdir!(dir)
  end

  test "sync_directory succeeds on a local directory and rejects invalid paths", %{dir: dir} do
    assert :ok = File.sync_directory(dir)
    assert {:error, :invalid_directory} = File.sync_directory(:not_a_path)
    assert {:error, _} = File.sync_directory(Path.join(dir, "missing"))
  end

  test "RootAuthority.trusted_directory_stat?/3 distinguishes private endpoints and sticky ancestors" do
    assert RootAuthority.trusted_directory_stat?(
             %{type: :directory, uid: 1000, mode: 0o40700},
             1000,
             :private
           )

    refute RootAuthority.trusted_directory_stat?(
             %{type: :directory, uid: 0, mode: 0o40755},
             1000,
             :private
           )

    refute RootAuthority.trusted_directory_stat?(
             %{type: :directory, uid: 1000, mode: 0o41777},
             1000,
             :private
           )

    assert RootAuthority.trusted_directory_stat?(
             %{type: :directory, uid: 0, mode: 0o41777},
             1000,
             :ancestor
           )

    assert RootAuthority.trusted_directory_stat?(
             %{type: :directory, uid: 0, mode: 0o40755},
             1000,
             :ancestor
           )

    refute RootAuthority.trusted_directory_stat?(
             %{type: :directory, uid: 0, mode: 0o40777},
             1000,
             :ancestor
           )

    refute RootAuthority.trusted_directory_stat?(
             %{type: :regular, uid: 1000, mode: 0o100600},
             1000,
             :private
           )
  end
end
