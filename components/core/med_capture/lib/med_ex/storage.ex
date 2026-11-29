defmodule MedEx.Storage do
  @moduledoc false
  alias MedEx.Storage.{Transfer, Usage}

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
    :predecessor_depth
  ]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}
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
  @moduledoc "An immutable index bound to expected technical identity and exclusive root provenance."
  @enforce_keys [:artifact_dir, :index, :index_digest, :provenance, :segments]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}
end
