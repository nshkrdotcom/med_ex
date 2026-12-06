defmodule MedEx.Storage.RootLock do
  @moduledoc """
  Exclusive Linux flock custody. Prepare is not authority: the owner must
  validate the root and lock inode before activation. An active guardian never
  releases on owner death; loss of custody stops the service domain.
  """

  import Bitwise
  alias MedEx.Storage.Objects

  @doc "Create the lock inode once, durably, and return its checked identity."
  def ensure_file(path, uid), do: ensure_file(path, uid, fn _ -> :ok end)

  @doc false
  def ensure_file(path, uid, hook)
      when is_binary(path) and is_integer(uid) and is_function(hook, 1) do
    with :ok <- ensure_inode(path, hook),
         {:ok, identity} <- file_identity(path, uid),
         :ok <- Objects.sync_directory(Path.dirname(path)) do
      {:ok, identity}
    end
  end

  defp ensure_inode(path, hook) do
    case File.lstat(path) do
      {:ok, _} -> :ok
      {:error, :enoent} -> create_inode(path, hook)
      error -> error
    end
  end

  defp create_inode(path, hook) do
    tmp = path <> ".tmp." <> Objects.nonce()

    case :file.open(tmp, [:raw, :binary, :write, :exclusive]) do
      {:ok, fd} ->
        result = with :ok <- File.chmod(tmp, 0o600), do: :file.sync(fd)

        case :file.close(fd) do
          :ok ->
            link_inode(tmp, path, result, hook)

          _ ->
            System.halt(1)
        end

      error ->
        error
    end
  end

  defp link_inode(tmp, path, :ok, hook) do
    result = with :ok <- hook.(:before_link), do: File.ln(tmp, path)

    case result do
      :ok ->
        # Establish publication before removing our staging name. A failed
        # barrier leaves the staging name available for stopped inspection.
        with :ok <- hook.(:before_publish_sync),
             :ok <- Objects.sync_directory(Path.dirname(path)) do
          remove_stage(tmp, hook)
        end

      {:error, :eexist} ->
        # Another initializer won. Do not touch its final inode.
        remove_stage(tmp, hook)

      error ->
        # Do not discard the only staging evidence of uncertain publication.
        error
    end
  end

  defp link_inode(tmp, _path, error, hook) do
    # No publication was attempted. Only the staging name created by this
    # invocation is eligible for cleanup.
    case remove_stage(tmp, hook) do
      :ok -> error
      cleanup_error -> cleanup_error
    end
  end

  defp remove_stage(tmp, hook) do
    with :ok <- hook.(:before_remove),
         :ok <- File.rm(tmp),
         :ok <- hook.(:before_remove_sync) do
      Objects.sync_directory(Path.dirname(tmp))
    end
  end

  @doc "Return the exact private regular lock inode; never follow a link."
  def file_identity(path, uid) do
    case File.lstat(path) do
      {:ok, %{type: :regular, uid: ^uid, mode: mode, major_device: dev, inode: inode}}
      when band(mode, 0o022) == 0 ->
        {:ok, {dev, inode}}

      _ ->
        {:error, :untrusted_lock_file}
    end
  end

  @doc "Prepare a lock on an already validated absolute lock-file path."
  def prepare(path) when is_binary(path) do
    owner = self()
    tag = make_ref()
    {guardian, monitor} = spawn_monitor(fn -> guardian_init(owner, tag, path) end)

    receive do
      {:guardian_ready, ^guardian, ^tag, port} ->
        {:ok, guardian, monitor, port, tag}

      {:guardian_error, ^guardian, ^tag, reason} ->
        Process.demonitor(monitor, [:flush])
        {:error, reason}

      {:DOWN, ^monitor, :process, ^guardian, _} ->
        # A dead guardian is not evidence that its OS helper exited.
        System.halt(1)
    after
      4_000 -> System.halt(1)
    end
  end

  @doc "Activate only after the caller has verified the locked namespace."
  def activate(guardian, monitor, tag) do
    send(guardian, {:activate, self(), tag})

    receive do
      {:guardian_active, ^guardian, ^tag} -> :ok
      {:DOWN, ^monitor, :process, ^guardian, _} -> System.halt(1)
    after
      2_000 -> System.halt(1)
    end
  end

  @doc "Cancel a prepared, not yet activated lock."
  def cancel(guardian, monitor, tag) do
    send(guardian, {:cancel, self(), tag})

    receive do
      {:root_cancelled, ^guardian, ^tag} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, ^guardian, _} ->
        System.halt(1)
    after
      2_000 -> System.halt(1)
    end
  end

  @doc "Release only after the owner has proved every physical obligation retired."
  def release(guardian, monitor, tag) do
    send(guardian, {:release, self(), tag})

    receive do
      {:root_released, ^guardian, ^tag} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, ^guardian, _} ->
        System.halt(1)
    after
      2_000 -> System.halt(1)
    end
  end

  @doc false
  def handshake(received, bytes) when is_binary(received) and is_binary(bytes) do
    expected = "locked\n"

    if byte_size(received) + byte_size(bytes) > byte_size(expected) do
      {:error, :root_lock_failed}
    else
      value = received <> bytes

      cond do
        value == expected -> :ok
        String.starts_with?(expected, value) -> {:more, value}
        true -> {:error, :root_lock_failed}
      end
    end
  end

  defp guardian_init(owner, tag, path) do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(owner)

    case System.find_executable("flock") do
      nil ->
        send(owner, {:guardian_error, self(), tag, :flock_required})

      executable ->
        port =
          Port.open({:spawn_executable, String.to_charlist(executable)}, [
            :binary,
            :exit_status,
            :use_stdio,
            args:
              Enum.map(
                [
                  "--nonblock",
                  "--no-fork",
                  path,
                  "sh",
                  "-c",
                  "echo locked && IFS= read -r release && test \"$release\" = release"
                ],
                &String.to_charlist/1
              )
          ])

        activate_guardian(port, owner, monitor, tag)
    end
  end

  defp activate_guardian(port, owner, monitor, tag) do
    case await_lock(port, "", System.monotonic_time(:millisecond) + 2_000) do
      :ok ->
        send(owner, {:guardian_ready, self(), tag, port})
        guardian_ready(owner, monitor, tag, port)

      {:error, reason, :exited} ->
        send(owner, {:guardian_error, self(), tag, reason})

      {:error, reason, :unretired} ->
        cancel_port(port)
        send(owner, {:guardian_error, self(), tag, reason})
    end
  end

  defp await_lock(port, received, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :root_lock_timeout, :unretired}
    else
      receive_lock(port, received, deadline)
    end
  end

  defp receive_lock(port, received, deadline) do
    receive do
      {^port, {:data, bytes}} ->
        case handshake(received, bytes) do
          :ok -> :ok
          {:more, value} -> await_lock(port, value, deadline)
          {:error, reason} -> {:error, reason, :unretired}
        end

      {^port, {:exit_status, 1}} ->
        {:error, :root_in_use, :exited}

      {^port, {:exit_status, _}} ->
        {:error, :root_lock_failed, :exited}

      {:EXIT, ^port, _} ->
        # The exit_status message, not the port EXIT, is the helper receipt.
        await_lock(port, received, deadline)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        {:error, :root_lock_timeout, :unretired}
    end
  end

  defp guardian_ready(owner, monitor, tag, port) do
    receive do
      {:activate, ^owner, ^tag} ->
        receive do
          {^port, {:data, _}} -> System.halt(1)
          {^port, {:exit_status, _}} -> System.halt(1)
          {:EXIT, ^port, _} -> System.halt(1)
        after
          0 ->
            if Port.info(port) == nil, do: System.halt(1)
            send(owner, {:guardian_active, self(), tag})
            guardian_active(owner, monitor, tag, port)
        end

      {:cancel, ^owner, ^tag} ->
        :ok = cancel_port(port)
        send(owner, {:root_cancelled, self(), tag})

      {:DOWN, ^monitor, :process, ^owner, _} ->
        cancel_port(port)

      {^port, {:data, _}} ->
        cancel_port(port)

      {^port, {:exit_status, _}} ->
        :ok

      {:EXIT, ^port, _} ->
        cancel_port(port)
    after
      3_000 -> cancel_port(port)
    end
  end

  defp guardian_active(owner, monitor, tag, port) do
    receive do
      {:release, ^owner, ^tag} ->
        :ok = release_port(port)
        send(owner, {:root_released, self(), tag})

      {:DOWN, ^monitor, :process, ^owner, _} ->
        System.halt(1)

      {^port, {:data, _}} ->
        System.halt(1)

      {^port, {:exit_status, _}} ->
        System.halt(1)

      {:EXIT, ^port, _} ->
        System.halt(1)

      _ ->
        guardian_active(owner, monitor, tag, port)
    end
  end

  # The shell is the flock owner (--no-fork). Ask it to exit and wait for
  # its OS exit status. Port.close or a DOWN alone cannot prove retirement.
  defp cancel_port(port) do
    request_exit(port)
    await_exit(port, System.monotonic_time(:millisecond) + 1_000, :cancel)
  end

  defp release_port(port) do
    request_exit(port)
    await_exit(port, System.monotonic_time(:millisecond) + 1_000, :release)
  end

  defp request_exit(port) do
    if Port.info(port) != nil do
      # Do not block the guardian on a helper that is no longer reading.
      if not Port.command(port, "release\n", [:nosuspend]), do: System.halt(1)
    end
  rescue
    # The helper may have exited just before command; await its status anyway.
    ArgumentError -> :ok
  end

  defp await_exit(port, deadline, mode) do
    if System.monotonic_time(:millisecond) >= deadline, do: System.halt(1)

    receive do
      {^port, {:exit_status, 0}} -> :ok
      {^port, {:exit_status, _}} when mode == :cancel -> :ok
      {^port, {:exit_status, _}} -> System.halt(1)
      {^port, {:data, _}} when mode == :release -> System.halt(1)
      {^port, {:data, _}} -> await_exit(port, deadline, mode)
      {:EXIT, ^port, _} -> await_exit(port, deadline, mode)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> System.halt(1)
    end
  end
end
