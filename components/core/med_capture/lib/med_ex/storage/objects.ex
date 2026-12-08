defmodule MedEx.Storage.Objects do
  @moduledoc false

  alias MedEx.{ContractRules, Storage}
  alias MedEx.Storage.{EffectiveUID, RootAuthority}

  # The host has already established exclusive root custody. Never create or
  # replace a directory here; namespace creation has its own durable barrier.
  def install(dir, name, bytes, opts)
      when is_binary(dir) and is_binary(name) and is_binary(bytes) and is_list(opts) do
    case validate_install(dir, name, bytes, opts) do
      {:ok, temp, hook} -> install_validated(Path.join(dir, name), temp, bytes, hook)
      :error -> {:error, {:not_committed, :invalid_immutable_target}}
    end
  rescue
    error ->
      Storage.report_failure(:error, error, __STACKTRACE__)
      {:error, {:unknown, :immutable_install_exception}}
  catch
    kind, reason ->
      Storage.report_failure(kind, reason, __STACKTRACE__)
      {:error, {:unknown, :immutable_install_exception}}
  end

  def install(_, _, _, _), do: {:error, {:not_committed, :invalid_immutable_target}}

  defp validate_install(dir, name, bytes, opts) do
    with true <- Keyword.keyword?(opts),
         max when is_integer(max) and max in 1..268_435_456 <- opts[:max_bytes],
         true <- byte_size(bytes) in 1..max and ContractRules.path_id?(name),
         true <- Path.type(dir) == :absolute and Path.expand(dir) == dir,
         :ok <- validate_private_dir(dir),
         {:ok, temp} <- temp_path(dir, name, opts[:namespace]),
         hook when is_function(hook, 1) <- Keyword.get(opts, :hook, fn _ -> :ok end) do
      {:ok, temp, hook}
    else
      _ -> :error
    end
  end

  defp validate_private_dir(dir) do
    with {:ok, uid} <- EffectiveUID.resolve(),
         {:ok, stat} <- File.lstat(dir),
         true <- RootAuthority.trusted_directory_stat?(stat, uid, :private) do
      :ok
    else
      _ -> :error
    end
  end

  defp install_validated(target, temp, bytes, hook) do
    case File.lstat(target) do
      {:error, :enoent} -> stage_and_publish(temp, target, bytes, hook)
      {:ok, _} -> confirm_existing(target, bytes)
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  # These are the existing recognized staging namespaces. No new recovery
  # format or wildcard cleanup policy is introduced.
  defp temp_path(dir, _name, :index), do: {:ok, Path.join(dir, ".#{nonce()}.part")}
  defp temp_path(dir, name, :manifest), do: {:ok, Path.join(dir, name <> ".tmp-" <> nonce())}

  defp temp_path(dir, name, :spool) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    {:ok, Path.join(dir, name <> ".tmp." <> suffix)}
  end

  defp temp_path(_, _, _), do: {:error, :invalid_namespace}

  defp stage_and_publish(temp, target, bytes, hook) do
    case :file.open(temp, [:raw, :binary, :write, :exclusive]) do
      {:ok, fd} ->
        finish_staged(
          checked_close(fd, fn -> write_staged(fd, temp, bytes, hook) end),
          temp,
          target,
          bytes,
          hook
        )

      {:error, reason} ->
        {:error, {:not_committed, reason}}
    end
  end

  defp write_staged(fd, temp, bytes, hook) do
    with :ok <- File.chmod(temp, 0o600),
         :ok <- :file.write(fd, bytes),
         :ok <- hook.(:before_object_sync),
         :ok <- :file.sync(fd),
         do: hook.(:after_object_sync)
  end

  defp finish_staged(:ok, temp, target, bytes, hook), do: publish(temp, target, bytes, hook)

  defp finish_staged({:error, reason}, temp, _target, _bytes, _hook) do
    cleanup_temp(temp)
    {:error, {:not_committed, reason}}
  end

  defp publish(temp, target, bytes, hook) do
    case hook.(:before_object_link) do
      :ok ->
        publish_link(temp, target, bytes, hook)

      {:error, reason} ->
        cleanup_temp(temp)
        {:error, {:not_committed, reason}}
    end
  end

  defp publish_link(temp, target, bytes, hook) do
    result =
      case File.ln(temp, target) do
        :ok -> :ok
        {:error, :eexist} -> verify_existing_and_sync(target, bytes)
        {:error, reason} -> {:error, {:not_committed, reason}}
      end

    case result do
      :ok ->
        with :ok <- hook.(:after_object_link),
             :ok <- sync_directory(Path.dirname(target)),
             :ok <- hook.(:after_object_install) do
          cleanup_temp(temp)
          :ok
        else
          {:error, reason} -> {:error, {:unknown, reason}}
        end

      {:error, {:not_committed, _}} = error ->
        cleanup_temp(temp)
        error

      {:error, :immutable_conflict} = error ->
        cleanup_temp(temp)
        error

      {:error, {:read_failed, _}} = error ->
        cleanup_temp(temp)
        error

      {:error, reason} ->
        {:error, {:unknown, reason}}
    end
  end

  defp confirm_existing(target, bytes) do
    with :ok <- verify_existing_and_sync(target, bytes),
         :ok <- sync_directory(Path.dirname(target)) do
      :ok
    else
      {:error, :immutable_conflict} = error -> error
      {:error, {:read_failed, _}} = error -> error
      {:error, reason} -> {:error, {:unknown, reason}}
    end
  end

  defp verify_existing_and_sync(path, bytes) do
    size = byte_size(bytes)

    with {:ok, %{size: ^size} = stamp} <- regular_file_stamp(path, size),
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      checked_close(fd, fn -> verify_existing_fd(fd, path, bytes, size, stamp) end)
    else
      {:error, {:read_failed, _}} = error -> error
      {:error, reason} when reason != :invalid_regular_file -> {:error, {:read_failed, reason}}
      _ -> {:error, :immutable_conflict}
    end
  end

  defp verify_existing_fd(fd, path, bytes, size, stamp) do
    with {:ok, before} <- existing_read(:file.read_file_info(fd, time: :posix)),
         true <- file_stamp(File.Stat.from_record(before)) == stamp,
         {:ok, ^bytes} <- existing_read(:file.read(fd, size + 1)),
         :ok <- :file.sync(fd),
         {:ok, after_record} <- existing_read(:file.read_file_info(fd, time: :posix)),
         true <- file_stamp(File.Stat.from_record(after_record)) == stamp,
         {:ok, ^stamp} <- regular_file_stamp(path, size) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :immutable_conflict}
    end
  end

  defp existing_read({:error, reason}), do: {:error, {:read_failed, reason}}
  defp existing_read(result), do: result

  # Temp cleanup cannot revoke a published final. An uncertain barrier leaves
  # the recognizable staging file for recovery, not a replacement candidate.
  defp cleanup_temp(temp) do
    result =
      case File.rm(temp) do
        :ok -> sync_directory(Path.dirname(temp))
        {:error, :enoent} -> :ok
        error -> error
      end

    if result != :ok, do: Storage.report_failure(:error, :immutable_temp_cleanup, [])
    :ok
  catch
    kind, reason ->
      Storage.report_failure(kind, reason, __STACKTRACE__)
      :ok
  end

  defp checked_close(fd, fun) do
    result =
      try do
        fun.()
      catch
        kind, reason ->
          Storage.report_failure(kind, reason, __STACKTRACE__)
          {:error, :file_operation_exception}
      end

    :ok = require_read_close(fd)
    result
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

  def sync_directory(dir) when is_binary(dir) do
    with {:ok, fd} <- :file.open(dir, [:raw, :read, :directory]),
         do: checked_close(fd, fn -> :file.sync(fd) end)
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
          {:error, :invalid_regular_file} = error -> error
          {:error, {:read_failed, _}} = error -> error
          {:error, reason} -> {:error, {:read_failed, reason}}
          _ -> {:error, :invalid_regular_file}
        end
      after
        require_read_close(fd)
      end
    else
      {:error, :enoent} -> {:error, :invalid_regular_file}
      {:error, :invalid_regular_file} = error -> error
      {:error, {:read_failed, _}} = error -> error
      {:error, reason} -> {:error, {:read_failed, reason}}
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
          {:error, :invalid_regular_file} -> {:error, :invalid_chunk_payload}
          {:error, {:read_failed, _}} = error -> error
          {:error, reason} -> {:error, {:read_failed, reason}}
          _ -> {:error, :invalid_chunk_payload}
        end
      after
        require_read_close(fd)
      end
    else
      {:error, reason} when reason in [:enoent, :invalid_regular_file] ->
        {:error, :invalid_chunk_payload}

      {:error, {:read_failed, _}} = error ->
        error

      {:error, reason} ->
        {:error, {:read_failed, reason}}

      _ ->
        {:error, :invalid_chunk_payload}
    end
  end

  defp require_read_close(fd) do
    case :file.close(fd) do
      :ok -> :ok
      _ -> System.halt(1)
    end
  rescue
    _ -> System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  def regular_file_stamp(path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, size: size} = stat} when size in 1..max_bytes//1 ->
        {:ok, file_stamp(stat)}

      {:error, reason} when reason != :enoent ->
        {:error, {:read_failed, reason}}

      _ ->
        {:error, :invalid_regular_file}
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
    # The helper participates in physical proof. A deadline or excess output
    # without positive exit status is an unretired OS obligation, not a normal
    # proof refusal. Halt the owning service rather than release its root.
    args = ["--printf=%d:%i:%s:%f:%u:%y:%z\\0", "--" | batch]

    port =
      Port.open({:spawn_executable, String.to_charlist(executable)}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        args: Enum.map(args, &String.to_charlist/1),
        env: [{~c"LC_ALL", ~c"C"}]
      ])

    deadline = System.monotonic_time(:millisecond) + 2_000

    case checked_stamp_output(port, deadline, length(batch) * 513) do
      {:ok, output} ->
        parse_stamp_batch(output, length(batch), acc)

      :error ->
        {:halt, {:error, :change_stamp_unavailable}}
    end
  end

  defp parse_stamp_batch(output, count, acc) do
    stamps = :binary.split(output, <<0>>, [:global])

    case Enum.split(stamps, count) do
      {records, [""]} when length(records) == count ->
        if Enum.all?(records, &(byte_size(&1) in 1..512)),
          do: {:cont, {:ok, [records | acc]}},
          else: {:halt, {:error, :change_stamp_unavailable}}

      _ ->
        {:halt, {:error, :change_stamp_unavailable}}
    end
  end

  defp checked_stamp_output(port, deadline, limit) do
    stamp_output(port, deadline, limit, <<>>)
  rescue
    _ -> System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  defp stamp_output(port, deadline, limit, output) do
    left = deadline - System.monotonic_time(:millisecond)
    if left <= 0, do: System.halt(1)

    receive do
      {^port, {:data, bytes}} when byte_size(output) + byte_size(bytes) <= limit ->
        stamp_output(port, deadline, limit, output <> bytes)

      {^port, {:data, _}} ->
        System.halt(1)

      {^port, {:exit_status, 0}} ->
        {:ok, output}

      {^port, {:exit_status, _}} ->
        :error

      {:EXIT, ^port, _} ->
        stamp_output(port, deadline, limit, output)
    after
      left -> System.halt(1)
    end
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
