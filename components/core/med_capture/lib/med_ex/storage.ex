defmodule MedEx.Storage do
  @moduledoc false
  alias MedEx.Storage.{Transfer, Usage}
  require Logger

  # Storage errors may carry paths, buffers or complete GenServer calls. Keep
  # the exception class and code locations, not the exception message or args.
  def report_failure(kind, reason, stacktrace) do
    locations =
      stacktrace
      |> Enum.take(8)
      |> Enum.map_join(" <- ", &location/1)

    Logger.warning(
      "medex_storage_failure kind=#{kind} reason=#{failure_code(reason)} at=#{locations}"
    )
  end

  defp location({module, function, args, info}) when is_list(args),
    do: location({module, function, length(args), info})

  defp location({module, function, arity, info})
       when is_atom(module) and is_atom(function) and is_integer(arity) and is_list(info) do
    mfa = Exception.format_mfa(module, function, arity)

    case List.keyfind(info, :line, 0) do
      {:line, line} when is_integer(line) -> "#{mfa}:#{line}"
      _ -> mfa
    end
  end

  defp location(_), do: "redacted"

  defp failure_code(%{__exception__: true, __struct__: module, reason: reason})
       when is_atom(module) and is_atom(reason),
       do: inspect({module, reason})

  defp failure_code(%{__exception__: true, __struct__: module}) when is_atom(module),
    do: inspect(module)

  defp failure_code({%{__exception__: true} = error, trace}) when is_list(trace),
    do: failure_code(error)

  defp failure_code({cause, {module, function, args}})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: failure_code(cause)

  defp failure_code({reason, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_code(_), do: "unclassified"

  @callback open(keyword()) ::
              Transfer.t() | {:error, {:not_committed | :unknown, term()}}
  @callback commit_batch(term(), {:group, map()} | {:gap, map()}, integer()) ::
              Transfer.t()
  @callback usage(term()) :: Usage.t()
  @callback lookup(term(), :frame | :gap, term()) :: {:ok, binary()} | :missing
  @callback seal(term(), :finished | :interrupted | :failed, term(), integer()) :: Transfer.t()
  @callback close(term()) :: :ok | {:error, term()}
end

defmodule MedEx.Storage.Transfer do
  @moduledoc false
  @enforce_keys [:handle, :result]
  defstruct @enforce_keys
  @type t :: %__MODULE__{handle: term(), result: {:ok, term()} | {:error, term()}}
end

defmodule MedEx.Storage.Usage do
  @moduledoc false
  @enforce_keys [
    :raw_bytes,
    :frame_count,
    :span_count,
    :journal_bytes,
    :journal_generation,
    :aggregate_generations,
    :index_bytes,
    :predecessor_depth,
    :chunk_offset,
    :preamble_bytes
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          raw_bytes: non_neg_integer(),
          frame_count: non_neg_integer(),
          span_count: non_neg_integer(),
          journal_bytes: non_neg_integer(),
          journal_generation: non_neg_integer(),
          aggregate_generations: non_neg_integer(),
          index_bytes: non_neg_integer(),
          predecessor_depth: non_neg_integer(),
          chunk_offset: non_neg_integer(),
          preamble_bytes: non_neg_integer()
        }

  @field_count length(@enforce_keys) + 1
  @spec valid?(term()) :: boolean()
  def valid?(%__MODULE__{} = usage) when map_size(usage) == @field_count do
    Enum.all?(@enforce_keys, fn key ->
      value = Map.get(usage, key)
      is_integer(value) and value >= 0
    end)
  end

  def valid?(_), do: false
end

defmodule MedEx.Storage.RecoveredPrefix do
  @moduledoc "Verified read-only journal facts. Provenance is scoped to one exclusive root owner."
  @enforce_keys [
    :artifact_dir,
    :stream,
    :fence,
    :receipt,
    :cursor,
    :index,
    :index_digest,
    :terminal_recorded,
    :index_status,
    :sealed,
    :torn_tail,
    :provenance
  ]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}
end

defmodule MedEx.Storage.VerifiedIndex do
  @moduledoc "An immutable index bound to expected identity and exclusive root provenance."
  @enforce_keys [:artifact_dir, :index, :index_digest, :provenance, :segments]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}
end
