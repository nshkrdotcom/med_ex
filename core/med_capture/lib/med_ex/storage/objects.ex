defmodule MedEx.Storage.Objects do
  @moduledoc false
  @block 65_536

  # The caller supplies its once-computed native/index digest. Existing immutable
  # destinations are still hashed from their actual bytes before reuse.
  def install(dir, name, bytes, hook, digest) do
    temp = Path.join(dir, ".#{nonce()}.part")

    with {:ok, fd} <- :file.open(temp, [:raw, :binary, :write, :exclusive]) do
      try do
        with :ok <- :file.write(fd, bytes),
             :ok <- hook.(:before_object_sync),
             :ok <- :file.sync(fd),
             :ok <- hook.(:after_object_sync),
             :ok <-
               link(temp, Path.join(dir, name), byte_size(bytes), digest),
             :ok <- sync_directory(dir),
             do: hook.(:after_object_install)
      after
        :file.close(fd)
        File.rm(temp)
      end
    end
  end

  def copy_prefix(from, dir, size) do
    temp = Path.join(dir, ".#{nonce()}.part")

    with {:ok, src} <- :file.open(from, [:raw, :binary, :read]) do
      try do
        with {:ok, dst} <- :file.open(temp, [:raw, :binary, :write, :exclusive]) do
          try do
            with {:ok, digest} <- transfer(src, dst, size, :crypto.hash_init(:sha256)),
                 :ok <- :file.sync(dst),
                 key = digest <> ".prefix",
                 :ok <- link(temp, Path.join(dir, key), size, digest),
                 :ok <- sync_directory(dir),
                 do: {:ok, key}
          after
            :file.close(dst)
            File.rm(temp)
          end
        end
      after
        :file.close(src)
      end
    end
  end

  defp transfer(_src, _dst, 0, hash),
    do: {:ok, :crypto.hash_final(hash) |> Base.encode16(case: :lower)}

  defp transfer(src, dst, left, hash) do
    case :file.read(src, min(left, @block)) do
      {:ok, bytes} ->
        with :ok <- :file.write(dst, bytes),
             do: transfer(src, dst, left - byte_size(bytes), :crypto.hash_update(hash, bytes))

      :eof ->
        {:error, :short_prefix}

      error ->
        error
    end
  end

  def verify(path, size, digest) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: ^size}} ->
        actual =
          File.stream!(path, @block)
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()
          |> Base.encode16(case: :lower)

        if actual == digest, do: :ok, else: {:error, :object_digest}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :invalid_object}
    end
  rescue
    e in File.Error -> {:error, e.reason}
  end

  def link(src, dst, size, digest) do
    case File.ln(src, dst) do
      :ok -> :ok
      {:error, :eexist} -> verify(dst, size, digest)
      error -> error
    end
  end

  def sync_directory(dir) when is_binary(dir) do
    with {:ok, fd} <- :file.open(String.to_charlist(dir), [:raw, :read, :directory]) do
      try do
        :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end

  def read_bounded_regular_file(path, max_bytes, hook \\ fn _ -> :ok end)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 and is_function(hook, 1) do
    with {:ok, stamp} <- regular_file_stamp(path, max_bytes),
         :ok <- hook.(:after_initial_lstat),
         {:ok, fd} <- :file.open(String.to_charlist(path), [:raw, :binary, :read]) do
      try do
        with :ok <- hook.(:before_fstat_before),
             {:ok, before_record} <- :file.read_file_info(fd, time: :posix),
             true <- file_stamp(File.Stat.from_record(before_record)) == stamp,
             :ok <- hook.(:before_read),
             {:ok, bytes} <- :file.read(fd, stamp.size + 1),
             true <- byte_size(bytes) == stamp.size,
             :ok <- hook.(:after_read),
             {:ok, after_record} <- :file.read_file_info(fd, time: :posix),
             true <- file_stamp(File.Stat.from_record(after_record)) == stamp,
             :ok <- hook.(:before_final_lstat),
             {:ok, ^stamp} <- regular_file_stamp(path, max_bytes) do
          {:ok, bytes, stamp}
        else
          _ -> {:error, :invalid_regular_file}
        end
      after
        :file.close(fd)
      end
    else
      _ -> {:error, :invalid_regular_file}
    end
  end

  def regular_file_stamp(path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, %{type: :regular, size: size} = stat} <- File.lstat(path, time: :posix),
         true <- size in 1..max_bytes do
      {:ok, file_stamp(stat)}
    else
      _ -> {:error, :invalid_regular_file}
    end
  end

  defp file_stamp(stat),
    do:
      Map.take(stat, [
        :type,
        :major_device,
        :minor_device,
        :inode,
        :size,
        :mode,
        :uid,
        :mtime,
        :ctime
      ])

  def nonce, do: :crypto.strong_rand_bytes(18) |> Base.url_encode64(padding: false)
end
