defmodule MedEx.Storage.EffectiveUID do
  @moduledoc """
  Resolve the fresh effective POSIX UID without PATH lookup or cached identity.
  Linux procfs is preferred. The bounded fallback accepts only a trusted,
  root-owned executable and parents, strict canonical output and timely exit.
  """
  @timeout 1_000
  @output_limit 32
  @status_limit 65_536
  @id_paths ["/usr/bin/id", "/bin/id", "/usr/lib/cargo/bin/coreutils/id"]
  @uid_line ~r/\AUid:[\t ]+([0-9]+)[\t ]+([0-9]+)[\t ]+([0-9]+)[\t ]+([0-9]+)[\t ]*\z/

  # Identity is resolved afresh at each ownership boundary, never cached in
  # application environment, a process dictionary or a VM-global registry.
  @spec resolve() :: {:ok, 0..0xFFFFFFFF} | {:error, atom()}
  def resolve do
    resolve(:os.type(), &read_status/0)
  end

  defp read_status do
    with {:ok, fd} <- :file.open(~c"/proc/self/status", [:read, :raw, :binary]) do
      try do
        read_status(fd, <<>>)
      after
        # Failure to retire the actual identity descriptor is not fallback authority.
        if :file.close(fd) != :ok, do: System.halt(1)
      end
    end
  end

  defp read_status(_fd, bytes) when byte_size(bytes) > @status_limit, do: {:ok, bytes}

  defp read_status(fd, bytes) do
    case :file.read(fd, @status_limit + 1 - byte_size(bytes)) do
      {:ok, next} -> read_status(fd, bytes <> next)
      :eof -> {:ok, bytes}
      {:error, _} = error -> error
    end
  end

  @doc false
  def resolve(platform, read_status), do: resolve(platform, read_status, &command/0)

  @doc false
  def resolve({:unix, :linux}, read_status, fallback) do
    case read_status.() do
      {:ok, status} -> parse_status(status)
      {:error, _} -> fallback.()
    end
  end

  def resolve({:unix, _}, _read_status, fallback), do: fallback.()
  def resolve(_, _, _), do: {:error, :unsupported_identity_platform}

  @doc false
  def parse_status(status) when is_binary(status) and byte_size(status) <= @status_limit do
    with [line] <- status |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "Uid:")),
         [_, real, effective, saved, filesystem] <-
           Regex.run(@uid_line, line),
         {:ok, _} <- uid(real),
         {:ok, value} <- uid(effective),
         {:ok, _} <- uid(saved),
         {:ok, _} <- uid(filesystem) do
      {:ok, value}
    else
      _ -> {:error, :invalid_effective_uid}
    end
  end

  def parse_status(_), do: {:error, :invalid_effective_uid}

  @doc false
  def parse_output(output) when is_binary(output) and byte_size(output) <= @output_limit,
    do: output |> String.replace_suffix("\n", "") |> uid()

  def parse_output(_), do: {:error, :invalid_effective_uid}

  defp uid(value) do
    with true <- byte_size(value) in 1..10,
         {uid, ""} <- Integer.parse(value),
         true <- uid in 0..0xFFFFFFFF and Integer.to_string(uid) == value do
      {:ok, uid}
    else
      _ -> {:error, :invalid_effective_uid}
    end
  end

  defp command do
    case Enum.find(@id_paths, &trusted_executable?/1) do
      nil ->
        {:error, :identity_command_unavailable}

      path ->
        port =
          Port.open({:spawn_executable, path}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: ["-u"]
          ])

        read_port(port, @timeout)
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :identity_command_unavailable}
  end

  defp trusted_executable?(path) do
    with {:ok, %{type: :regular, uid: 0, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o6022) == 0 and Bitwise.band(mode, 0o111) != 0 do
      trusted_directory?(Path.dirname(path))
    else
      _ -> false
    end
  end

  defp trusted_directory?(path) do
    with {:ok, %{type: :directory, uid: 0, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o022) == 0 do
      path == "/" or trusted_directory?(Path.dirname(path))
    else
      _ -> false
    end
  end

  @doc false
  def read_port(port, timeout) when is_port(port) and timeout in 1..@timeout do
    deadline = System.monotonic_time(:millisecond) + timeout
    result = collect(port, deadline, "")
    # collect returns only after actual exit status, so closing the remaining
    # BEAM port cannot stand in for OS retirement.
    close_retired_port(port)
    result
  end

  defp close_retired_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp collect(port, deadline, output) do
    if System.monotonic_time(:millisecond) >= deadline do
      retire_port(port, deadline + @timeout, {:error, :identity_timeout})
    else
      receive do
        {^port, {:data, bytes}} when byte_size(output) + byte_size(bytes) <= @output_limit ->
          collect(port, deadline, output <> bytes)

        {^port, {:data, _}} ->
          retire_port(port, deadline + @timeout, {:error, :invalid_effective_uid})

        {^port, {:exit_status, 0}} ->
          if System.monotonic_time(:millisecond) < deadline,
            do: parse_output(output),
            else: {:error, :identity_timeout}

        {^port, {:exit_status, _}} ->
          {:error, :identity_command_failed}

        {:EXIT, ^port, _} ->
          retire_port(port, deadline + @timeout, {:error, :identity_command_failed})
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          retire_port(port, deadline + @timeout, {:error, :identity_timeout})
      end
    end
  end

  # Port.close and port EXIT alone are not positive OS helper retirement.
  # Discard further output without retaining it and wait for the actual status.
  defp retire_port(port, deadline, result) do
    if System.monotonic_time(:millisecond) >= deadline, do: System.halt(1)

    receive do
      {^port, {:exit_status, _}} -> result
      {^port, {:data, _}} -> retire_port(port, deadline, result)
      {:EXIT, ^port, _} -> retire_port(port, deadline, result)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> System.halt(1)
    end
  end
end
