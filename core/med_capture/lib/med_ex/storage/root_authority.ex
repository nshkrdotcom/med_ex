defmodule MedEx.Storage.RootAuthority do
  @moduledoc """
  Checked client for a host's exclusive local root authority. This module owns no
  process, lock or permission. The actual caller asks the host for a fresh proof
  and validates its canonical root and trusted path against the effective UID.

  Writable consumers use `request/2`. Immutable SDK readers use the separate
  read request so a read cannot enlist a caller in writable fail-stop tracking.
  Hosts must implement both messages; neither request falls back to the other.
  """
  alias MedEx.Storage.EffectiveUID

  @type proof :: %{root: binary(), token: reference()}
  @spec request(pid(), binary()) :: {:ok, proof()} | {:error, atom()}
  def request(owner, path), do: request(owner, path, :med_ex_root_ownership)

  @doc false
  def request_read(owner, path), do: request(owner, path, :med_ex_read_root_ownership)

  @doc "Recheck an exact prior proof in the current caller; never mint or normalize one."
  @spec check(pid(), binary(), proof()) :: :ok | {:error, atom()}
  def check(owner, path, expected) do
    if valid_proof?(expected) do
      case request(owner, path) do
        {:ok, ^expected} -> :ok
        {:ok, _} -> {:error, :root_ownership_lost}
        {:error, _} = error -> error
      end
    else
      {:error, :root_ownership_lost}
    end
  end

  defp request(owner, path, operation) when is_pid(owner) and is_binary(path) do
    with true <- node(owner) == node() and Process.alive?(owner) and canonical?(path),
         {:ok, proof} <- GenServer.call(owner, {operation, path}, 1_000),
         true <- valid_proof?(proof),
         true <- within_root?(path, proof.root),
         {:ok, uid} <- EffectiveUID.resolve(),
         :ok <- trusted_root(proof.root, uid),
         :ok <- check_ancestors(path, uid) do
      {:ok, proof}
    else
      _ -> {:error, :untrusted_root}
    end
  catch
    :exit, reason ->
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      {:error, :root_owner_unavailable}
  end

  defp request(_, _, _), do: {:error, :root_owner_required}

  defp valid_proof?(%{root: root, token: token} = proof) when map_size(proof) == 2,
    do: is_reference(token) and canonical?(root)

  defp valid_proof?(_), do: false

  defp canonical?(path) when is_binary(path) do
    String.valid?(path) and not String.contains?(path, <<0>>) and
      Path.type(path) == :absolute and Path.expand(path) == path and
      (path == "/" or not String.ends_with?(path, "/"))
  end

  defp canonical?(_), do: false
  defp within_root?(_path, "/"), do: true
  defp within_root?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp trusted_root(root, uid) do
    with {:ok, %{type: :directory, uid: ^uid, mode: mode}} <- File.lstat(root),
         true <- Bitwise.band(mode, 0o022) == 0 do
      :ok
    else
      _ -> {:error, :untrusted_root}
    end
  end

  defp check_ancestors(path, uid) do
    case File.lstat(path) do
      {:error, :enoent} ->
        check_ancestors(Path.dirname(path), uid)

      {:ok, %{type: :directory, uid: owner, mode: mode}} when owner == uid or owner == 0 ->
        # Sticky ancestors protect the owned next directory from replacement;
        # the granted root itself has the stricter ownership and mode check.
        if Bitwise.band(mode, 0o022) == 0 or Bitwise.band(mode, 0o1000) != 0 do
          if path == "/", do: :ok, else: check_ancestors(Path.dirname(path), uid)
        else
          {:error, :untrusted_root_permissions}
        end

      _ ->
        {:error, :untrusted_root_path}
    end
  end
end
