defmodule MedEx.Storage.Objects do
  @moduledoc false

  # The caller supplies its once-computed index digest. Existing immutable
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

  def verify(path, size, digest) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: ^size}} ->
        verify_hash(path, size, digest)

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :invalid_object}
    end
  end

  defp verify_hash(path, size, digest) do
    with {:ok, bytes, _stamp} <- read_bounded_regular_file(path, size) do
      if MedEx.Serialization.sha256(bytes) == digest, do: :ok, else: {:error, :object_digest}
    end
  end

  def link(src, dst, size, digest) do
    case File.ln(src, dst) do
      :ok -> :ok
      {:error, :eexist} -> verify(dst, size, digest)
      error -> error
    end
  end

  def sync_directory(dir) when is_binary(dir) do
    with {:ok, fd} <- :file.open(dir, [:raw, :read, :directory]) do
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
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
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

  def read_range(path, offset, length, max_bytes)
      when is_integer(offset) and offset >= 0 and is_integer(length) and length > 0 do
    with {:ok, stamp} <- regular_file_stamp(path, max_bytes),
         true <- offset + length <= stamp.size,
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        with {:ok, before_record} <- :file.read_file_info(fd, time: :posix),
             true <- file_stamp(File.Stat.from_record(before_record)) == stamp,
             {:ok, bytes} <- :file.pread(fd, offset, length),
             true <- byte_size(bytes) == length,
             {:ok, after_record} <- :file.read_file_info(fd, time: :posix),
             true <- file_stamp(File.Stat.from_record(after_record)) == stamp,
             {:ok, ^stamp} <- regular_file_stamp(path, max_bytes) do
          {:ok, bytes}
        else
          _ -> {:error, :invalid_chunk_payload}
        end
      after
        :file.close(fd)
      end
    else
      _ -> {:error, :invalid_chunk_payload}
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

  # OTP's File.Stat timestamps have only whole-second precision. GNU stat
  # supplies nanosecond ctime/mtime for invalidating a continuously verified
  # same-root handoff without reading already confirmed waveform payloads.
  def change_stamp(path) do
    case change_stamps([path]) do
      {:ok, [stamp]} -> {:ok, stamp}
      error -> error
    end
  end

  def change_stamps(paths) when is_list(paths) do
    case System.find_executable("stat") do
      executable when is_binary(executable) ->
        paths
        |> Enum.chunk_every(128)
        |> Enum.reduce_while({:ok, []}, &collect_stamps(executable, &1, &2))
        |> case do
          {:ok, batches} -> {:ok, batches |> Enum.reverse() |> List.flatten()}
          error -> error
        end

      _ ->
        {:error, :change_stamp_unavailable}
    end
  rescue
    _ -> {:error, :change_stamp_unavailable}
  end

  defp collect_stamps(executable, batch, {:ok, acc}) do
    {output, code} =
      System.cmd(executable, ["--printf=%d:%i:%s:%f:%u:%y:%z\\0", "--" | batch],
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}]
      )

    stamps = String.split(output, <<0>>, trim: true)

    if code == 0 and length(stamps) == length(batch) and
         Enum.all?(stamps, &(byte_size(&1) in 1..512)),
       do: {:cont, {:ok, [stamps | acc]}},
       else: {:halt, {:error, :change_stamp_unavailable}}
  end

  def file_stamp(stat),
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
