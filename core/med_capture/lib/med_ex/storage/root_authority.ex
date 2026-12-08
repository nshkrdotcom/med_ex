defmodule MedEx.Storage.RootAuthority do
  @moduledoc """
  Checked client for a host's exclusive local root authority. This module owns no
  process, lock or permission. The actual caller asks the host for a fresh proof
  and validates its canonical root and trusted path against the effective UID.

  `request/2` and `check/3` are proof-only. Physical owners explicitly enroll
  before opening any handle and finish their own scope only after checked
  retirement. A process exit is never a retirement receipt.
  """
  alias MedEx.Storage.EffectiveUID

  @type proof :: %{root: binary(), token: reference()}
  @spec request(pid(), binary()) :: {:ok, proof()} | {:error, atom() | {:read_failed, term()}}
  def request(owner, path), do: request_proof(owner, path)

  @doc "Enroll the actual physical owner against an exact current root proof."
  @spec begin_consumer(pid(), binary(), proof(), :read | :write | {:read, reference()}) ::
          {:ok, {reference(), reference()}} | {:error, atom() | {:read_failed, term()}}
  def begin_consumer(owner, path, proof, mode)
      when mode in [:read, :write] or
             (is_tuple(mode) and tuple_size(mode) == 2 and elem(mode, 0) == :read and
                is_reference(elem(mode, 1))) do
    with :ok <- check(owner, path, proof) do
      scope = {proof.token, make_ref()}

      admit_consumer(owner, path, scope, mode)
    end
  end

  defp admit_consumer(owner, path, scope, mode) do
    parent = Process.get(:med_ex_scope_parent)

    case rpc(owner, {:med_ex_begin_consumer, path, scope, mode, parent}) do
      :ok -> {:ok, scope}
      :unanswered -> consumer_admission_status(owner, scope)
      {:error, _} = error -> error
      _ -> System.halt(1)
    end
  end

  defp consumer_admission_status(owner, scope) do
    case rpc(owner, {:med_ex_consumer_status, scope}) do
      :active -> {:ok, scope}
      :absent -> {:error, :root_scope_unavailable}
      _ -> System.halt(1)
    end
  end

  @doc "Release only the exact owner's scope after all handles and helpers have retired."
  @spec finish_consumer(
          pid(),
          {reference(), reference()},
          :not_started | :completed | :retired_unknown
        ) :: :ok
  def finish_consumer(owner, scope, outcome)
      when outcome in [:not_started, :completed, :retired_unknown] do
    finish_scope(owner, scope, outcome, true)
  end

  defp finish_scope(owner, scope, outcome, retry?) do
    case rpc(owner, {:med_ex_finish_consumer, scope, outcome}) do
      :ok ->
        :ok

      :unanswered ->
        # Same owner and epoch must still own this exact scope to repeat the
        # retirement acknowledgement. Absence alone proves nothing.
        case rpc(owner, {:med_ex_consumer_status, scope}) do
          {:retired, ^outcome} -> :ok
          :active when retry? -> finish_scope(owner, scope, outcome, false)
          _ -> System.halt(1)
        end

      _ ->
        System.halt(1)
    end
  end

  defp rpc(owner, message) do
    GenServer.call(owner, message, 1_000)
  catch
    :exit, _ -> :unanswered
  end

  @doc "Recheck an exact prior proof in the current caller; never mint or normalize one."
  @spec check(pid(), binary(), proof()) :: :ok | {:error, atom() | {:read_failed, term()}}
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

  defp request_proof(owner, path) when is_pid(owner) and is_binary(path) do
    with true <- node(owner) == node() and Process.alive?(owner) and canonical?(path),
         {:ok, proof} <- GenServer.call(owner, {:med_ex_root_ownership, path}, 1_000),
         true <- valid_proof?(proof),
         true <- within_root?(path, proof.root),
         {:ok, uid} <- inspection_uid(),
         :ok <- trusted_root(proof.root, uid),
         :ok <- check_ancestors(path, uid) do
      {:ok, proof}
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :untrusted_root}
    end
  catch
    :exit, reason ->
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      {:error, :root_owner_unavailable}
  end

  defp request_proof(_, _), do: {:error, :root_owner_required}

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

  @doc "Check whether a directory stat satisfies the private-endpoint or ancestor trust rules for `uid`."
  @spec trusted_directory_stat?(term(), non_neg_integer(), :private | :ancestor) :: boolean()
  def trusted_directory_stat?(%{type: :directory, uid: owner, mode: mode}, uid, :private)
      when is_integer(uid) and uid >= 0 and is_integer(mode),
      do: owner == uid and Bitwise.band(mode, 0o022) == 0

  def trusted_directory_stat?(%{type: :directory, uid: owner, mode: mode}, uid, :ancestor)
      when is_integer(uid) and uid >= 0 and is_integer(mode),
      do:
        owner in [0, uid] and
          (Bitwise.band(mode, 0o022) == 0 or Bitwise.band(mode, 0o1000) != 0)

  def trusted_directory_stat?(_, _, _), do: false

  defp inspection_uid do
    case EffectiveUID.resolve() do
      {:error, reason} -> {:error, {:read_failed, reason}}
      result -> result
    end
  end

  defp trusted_root(root, uid) do
    with {:ok, stat} <- File.lstat(root),
         true <- trusted_directory_stat?(stat, uid, :private) do
      :ok
    else
      {:error, reason} when reason != :enoent -> {:error, {:read_failed, reason}}
      _ -> {:error, :untrusted_root}
    end
  end

  defp check_ancestors(path, uid) do
    case File.lstat(path) do
      {:error, :enoent} ->
        check_ancestors(Path.dirname(path), uid)

      {:error, reason} ->
        {:error, {:read_failed, reason}}

      {:ok, %{type: :directory, uid: owner} = stat} when owner == uid or owner == 0 ->
        # Sticky ancestors protect the owned next directory from replacement;
        # the granted root itself has the stricter ownership and mode check.
        continue_ancestors(path, stat, uid)

      _ ->
        {:error, :untrusted_root_path}
    end
  end

  defp continue_ancestors(path, stat, uid) do
    cond do
      not trusted_directory_stat?(stat, uid, :ancestor) -> {:error, :untrusted_root_permissions}
      path == "/" -> :ok
      true -> check_ancestors(Path.dirname(path), uid)
    end
  end
end
