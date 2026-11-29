defmodule MedEx.Staged do
  @moduledoc "Volatile accepted progress. This value is never a receipt or a source-retention witness."
  @enforce_keys [
    :accepted_sequence,
    :accepted_sample,
    :pending_operations,
    :pending_bytes,
    :pending_encoded_bytes,
    :pressure?,
    :oldest_pending_mono,
    :classification
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          accepted_sequence: non_neg_integer(),
          accepted_sample: non_neg_integer(),
          pending_operations: non_neg_integer(),
          pending_bytes: non_neg_integer(),
          pending_encoded_bytes: non_neg_integer(),
          pressure?: boolean(),
          oldest_pending_mono: integer() | nil,
          classification: :fresh | :staged_duplicate | :committed_duplicate
        }
end

defmodule MedEx.Closed do
  @moduledoc "A synced terminal receipt after known resource closure. Independent verification remains required."
  @enforce_keys [:receipt, :status, :reason]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          receipt: MedEx.Receipt.t(),
          status: :finished | :interrupted | :failed,
          reason: binary()
        }
end
