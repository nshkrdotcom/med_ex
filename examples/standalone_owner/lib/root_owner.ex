defmodule StandaloneOwner.RootOwner do
  @moduledoc "Example-local exclusive root owner. Unexpected ownership loss stops the whole VM."
  use GenServer
  import Bitwise
  alias MedEx.Storage.EffectiveUID

  def start_link(root), do: GenServer.start_link(__MODULE__, {self(), root}, timeout: 5_000)

  @doc "Release only from the serialized creator, after every SDK authority consumer has exited normally."
  def stop(owner), do: GenServer.call(owner, :release_root, 5_000)

  @doc "An unknown outcome prevents graceful release for this root lifetime."
  def uncertain(owner), do: GenServer.call(owner, :uncertain)

  @impl true
  def init({creator, root}) when is_binary(root) do
    root = Path.expand(root)
    existed = File.exists?(root)

    with {:ok, uid} <- effective_uid(),
         :ok <- trusted_path(root, uid, true),
         :ok <- File.mkdir_p(root),
         :ok <- if(existed, do: :ok, else: File.chmod(root, 0o700)),
         {:ok, identity} <- path_identity(root, :directory, uid),
         :ok <- ensure_lock_file(root, uid),
         {:ok, guardian, monitor, port, tag} <- start_guardian(root),
         {:ok, lock_identity} <- path_identity(lock_path(root), :regular, uid) do
      state = %{
        root: root,
        uid: uid,
        identity: identity,
        lock_identity: lock_identity,
        token: make_ref(),
        creator: creator,
        guardian: guardian,
        guardian_monitor: monitor,
        port: port,
        tag: tag,
        consumers: %{},
        uncertain: false
      }

      if trusted?(state) do
        send(guardian, {:activate, self(), tag})

        receive do
          {:guardian_active, ^guardian, ^tag} -> {:ok, state}
          {:DOWN, ^monitor, :process, ^guardian, _} -> {:stop, :root_lock_lost}
        after
          2_000 -> {:stop, :root_lock_timeout}
        end
      else
        send(guardian, {:cancel, self(), tag})
        {:stop, :untrusted_root}
      end
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({operation, path}, {caller, _}, state)
      when operation in [:med_ex_root_ownership, :med_ex_read_root_ownership] and is_binary(path) do
    unless trusted?(state), do: System.halt(1)
    path = Path.expand(path)

    if not state.uncertain and
         (path == state.root or String.starts_with?(path, state.root <> "/")) do
      # SDK bounded filesystem workers outlive caller timeouts. Track the actual
      # process asking for authority, rather than the process awaiting its reply.
      consumers =
        if operation == :med_ex_read_root_ownership or caller == state.creator or
             Map.has_key?(state.consumers, caller),
           do: state.consumers,
           else: Map.put(state.consumers, caller, Process.monitor(caller))

      {:reply, {:ok, Map.take(state, [:root, :token])}, %{state | consumers: consumers}}
    else
      {:reply, {:error, :root_not_owned}, state}
    end
  end

  def handle_call(:uncertain, _, state), do: {:reply, :ok, %{state | uncertain: true}}

  def handle_call(:release_root, {creator, _}, %{creator: creator} = state) do
    cond do
      state.uncertain ->
        {:reply, {:error, :root_quiescence_unknown}, state}

      map_size(state.consumers) > 0 ->
        {:reply, {:error, :root_busy}, state}

      not trusted?(state) ->
        System.halt(1)

      true ->
        send(state.guardian, {:release, self(), state.tag})
        guardian = state.guardian
        tag = state.tag

        receive do
          {:root_released, ^guardian, ^tag} -> {:stop, :normal, :ok, state}
        after
          2_000 -> System.halt(1)
        end
    end
  end

  def handle_call(:release_root, _, state), do: {:reply, {:error, :creator_required}, state}
  def handle_call(_, _, state), do: {:reply, {:error, :invalid_request}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{guardian_monitor: ref} = state) do
    System.halt(1)
    {:stop, :root_lock_lost, state}
  end

  def handle_info({:DOWN, ref, :process, consumer, reason}, state) do
    case state.consumers[consumer] do
      ^ref ->
        # Process death is not cancellation of an OS write. Abnormal exits
        # poison this lifetime; only normal completion permits orderly release.
        {:noreply,
         %{
           state
           | consumers: Map.delete(state.consumers, consumer),
             uncertain: state.uncertain or reason != :normal
         }}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  # Deliberately no terminate/2 unlock. The independent guardian retains flock
  # when this process dies, including :kill, until fail-stop ends every worker.
  defp start_guardian(root) do
    owner = self()
    tag = make_ref()
    {guardian, monitor} = spawn_monitor(fn -> guardian_init(owner, tag, root) end)

    receive do
      {:guardian_ready, ^guardian, ^tag, port} -> {:ok, guardian, monitor, port, tag}
      {:guardian_error, ^guardian, ^tag, reason} -> {:error, reason}
      {:DOWN, ^monitor, :process, ^guardian, _} -> {:error, :root_lock_lost}
    after
      3_000 -> {:error, :root_lock_timeout}
    end
  end

  defp guardian_init(owner, tag, root) do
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
                  lock_path(root),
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
        value = received <> bytes

        cond do
          value == "locked\n" -> :ok
          String.starts_with?("locked\n", value) -> await_lock(port, value, deadline)
          true -> {:error, :root_lock_failed}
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
        send(owner, {:guardian_active, self(), tag})
        guardian_active(owner, monitor, tag, port)

      {:cancel, ^owner, ^tag} ->
        release_port(port)

      {:DOWN, ^monitor, :process, ^owner, _} ->
        release_port(port)

      {^port, {:exit_status, _}} ->
        :ok

      {:EXIT, ^port, _} ->
        :ok
    after
      3_000 -> release_port(port)
    end
  end

  defp guardian_active(owner, monitor, tag, port) do
    receive do
      {:release, ^owner, ^tag} ->
        :ok = release_port(port)
        send(owner, {:root_released, self(), tag})

      {:DOWN, ^monitor, :process, ^owner, _} ->
        System.halt(1)

      {^port, {:exit_status, _}} ->
        System.halt(1)

      {:EXIT, ^port, _} ->
        System.halt(1)

      _ ->
        guardian_active(owner, monitor, tag, port)
    end
  end

  defp release_port(port) do
    Port.command(port, "release\n")

    receive do
      {^port, {:exit_status, 0}} -> :ok
      {^port, {:exit_status, _}} -> System.halt(1)
    after
      1_000 -> System.halt(1)
    end
  end

  defp trusted?(state) do
    Process.alive?(state.guardian) and Port.info(state.port) != nil and
      effective_uid() == {:ok, state.uid} and trusted_path(state.root, state.uid, false) == :ok and
      path_identity(state.root, :directory, state.uid) == {:ok, state.identity} and
      path_identity(lock_path(state.root), :regular, state.uid) == {:ok, state.lock_identity}
  end

  defp effective_uid do
    case EffectiveUID.resolve() do
      {:ok, uid} -> {:ok, uid}
      {:error, _} -> {:error, :effective_uid_unavailable}
    end
  end

  defp path_identity(path, type, uid) do
    case File.lstat(path) do
      {:ok, %{type: ^type, uid: ^uid, mode: mode, major_device: device, inode: inode}}
      when (mode &&& 0o022) == 0 ->
        {:ok, {device, inode}}

      _ ->
        {:error, :untrusted_root}
    end
  end

  defp ensure_lock_file(root, uid) do
    path = lock_path(root)

    case File.open(path, [:write, :exclusive], fn _ -> File.chmod(path, 0o600) end) do
      {:ok, result} ->
        result

      {:error, :eexist} ->
        with {:ok, _} <- path_identity(path, :regular, uid), do: :ok

      error ->
        error
    end
  end

  defp trusted_path(root, uid, missing?) do
    paths = root |> Path.split() |> Enum.scan(&Path.join(&2, &1))

    if Enum.all?(paths, &trusted_directory?(&1, root, uid, missing?)),
      do: :ok,
      else: {:error, :untrusted_root}
  end

  defp trusted_directory?(path, root, uid, missing?) do
    case File.lstat(path) do
      {:error, :enoent} ->
        missing?

      {:ok, %{type: :directory, uid: owner, mode: mode}} ->
        trusted_permissions?(path == root, owner, uid, mode)

      _ ->
        false
    end
  end

  defp trusted_permissions?(true, owner, uid, mode),
    do: owner == uid and (mode &&& 0o022) == 0

  defp trusted_permissions?(false, owner, uid, mode) do
    owner in [0, uid] and ((mode &&& 0o022) == 0 or (owner == 0 and (mode &&& 0o1000) != 0))
  end

  defp lock_path(root), do: Path.join(root, ".capture-root.lock")
end
