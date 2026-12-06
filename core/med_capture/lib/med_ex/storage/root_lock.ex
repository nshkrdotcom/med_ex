defmodule MedEx.Storage.RootLock do
  @moduledoc """
  Exclusive Linux flock custody. Prepare is not authority: the owner must
  validate the root and lock inode before activation. An active guardian never
  releases on owner death; loss of custody stops the service domain.
  """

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
        {:error, :root_lock_lost}
    after
      3_000 ->
        send(guardian, {:cancel, owner, tag})
        Process.demonitor(monitor, [:flush])
        {:error, :root_lock_timeout}
    end
  end

  @doc "Activate only after the caller has verified the locked namespace."
  def activate(guardian, monitor, tag) do
    send(guardian, {:activate, self(), tag})

    receive do
      {:guardian_active, ^guardian, ^tag} -> :ok
      {:DOWN, ^monitor, :process, ^guardian, _} -> {:error, :root_lock_lost}
    after
      2_000 -> System.halt(1)
    end
  end

  @doc "Cancel a prepared, not yet activated lock."
  def cancel(guardian, tag), do: send(guardian, {:cancel, self(), tag})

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

      {:error, reason} ->
        if Port.info(port), do: Port.close(port)
        send(owner, {:guardian_error, self(), tag, reason})
    end
  end

  defp await_lock(port, received, deadline) do
    receive do
      {^port, {:data, bytes}} ->
        case handshake(received, bytes) do
          :ok -> :ok
          {:more, value} -> await_lock(port, value, deadline)
          error -> error
        end

      {^port, {:exit_status, _}} ->
        {:error, :root_in_use}

      {:EXIT, ^port, _} ->
        {:error, :root_in_use}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> {:error, :root_lock_timeout}
    end
  end

  defp guardian_ready(owner, monitor, tag, port) do
    receive do
      {:activate, ^owner, ^tag} ->
        receive do
          {^port, {:data, _}} -> cancel_port(port)
          {^port, {:exit_status, _}} -> :ok
          {:EXIT, ^port, _} -> :ok
        after
          0 ->
            send(owner, {:guardian_active, self(), tag})
            guardian_active(owner, monitor, tag, port)
        end

      {:cancel, ^owner, ^tag} ->
        cancel_port(port)

      {:DOWN, ^monitor, :process, ^owner, _} ->
        cancel_port(port)

      {^port, {:data, _}} ->
        cancel_port(port)

      {^port, {:exit_status, _}} ->
        :ok

      {:EXIT, ^port, _} ->
        :ok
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

  defp cancel_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  defp release_port(port) do
    Port.command(port, "release\n")

    receive do
      {^port, {:exit_status, 0}} -> :ok
      {^port, {:data, _}} -> System.halt(1)
      {^port, {:exit_status, _}} -> System.halt(1)
    after
      1_000 -> System.halt(1)
    end
  end
end
