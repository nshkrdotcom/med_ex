defmodule MedEx.RecordingLimits do
  @moduledoc """
  Structural recording budgets and optional narrower host admission policy.
  No SDK clock policy.
  """
  defstruct pending_bytes: 262_144,
            pending_frames: 16,
            max_frame_payload_bytes: 65_536,
            duration_seconds: nil,
            artifact_bytes: 536_870_912,
            frames: 1_000_000,
            spans: 100_000,
            generations: 100_000,
            journal_bytes: 268_435_456,
            index_bytes: 268_435_456,
            predecessor_depth: 32,
            chunk_bytes: 16_777_216

  @type t :: %__MODULE__{}
  @max_record 65_424
  @envelope_bytes 116

  def defaults, do: %__MODULE__{}
  def maximum, do: %{defaults() | pending_frames: 64}
  def new(%__MODULE__{} = limits), do: new(Map.from_struct(limits))

  def new(options) when is_list(options) do
    if Keyword.keyword?(options) and
         length(options) == length(Enum.uniq_by(options, &elem(&1, 0))),
       do: new(Map.new(options)),
       else: {:error, :invalid_limits}
  end

  def new(options) when is_map(options) do
    maxima = Map.from_struct(maximum())

    valid =
      Enum.all?(options, fn
        {:duration_seconds, nil} ->
          true

        {:duration_seconds, n} ->
          is_integer(n) and n > 0 and n <= 0xFFFFFFFFFFFFFFFF

        {key, n} ->
          Map.has_key?(maxima, key) and is_integer(n) and n > 0 and n <= Map.fetch!(maxima, key)
      end)

    if valid, do: {:ok, struct!(__MODULE__, options)}, else: {:error, :invalid_limits}
  end

  def new(_), do: {:error, :invalid_limits}
  def max_record_bytes, do: @max_record
  def envelope_bytes, do: @envelope_bytes

  def encoded_record_bytes(record),
    do: byte_size(MedEx.Serialization.bytes(record)) + @envelope_bytes

  def terminal_reserve_bytes do
    id = String.duplicate(<<0>>, 256)
    digest = String.duplicate("f", 64)

    max(
      encoded_record_bytes(%{
        schema: "medex.journal.v4",
        type: "terminal",
        status: "interrupted",
        reason: id
      }),
      encoded_record_bytes(%{
        schema: "medex.journal.v4",
        type: "terminal",
        status: "failed",
        reason: "duplicate_conflict",
        conflict: %{family: "frame", id: id, attempted: digest, stored: digest}
      })
    ) + preamble_reserve_bytes()
  end

  def preamble_bytes(fence, journal_id, stream_id),
    do:
      160 +
        byte_size(
          MedEx.Serialization.bytes(%{
            fence: fence,
            journal_id: journal_id,
            stream_id: stream_id
          })
        )

  def preamble_reserve_bytes do
    escaped = String.duplicate(<<0>>, 256)
    preamble_bytes(escaped, escaped, escaped)
  end

  @doc false
  def admit(%__MODULE__{} = limits, usage, pending, cursor, reserve) do
    roll = rollover_bytes(limits, usage, pending)

    cond do
      duration_exceeded?(limits.duration_seconds, cursor) ->
        {:error, :duration_limit}

      usage.raw_bytes + pending.bytes > limits.artifact_bytes ->
        {:error, :artifact_limit}

      usage.frame_count + pending.frames > limits.frames ->
        {:error, :frame_limit}

      usage.span_count + pending.spans + reserve.spans > limits.spans ->
        {:error, :integrity_span_limit}

      usage.aggregate_generations + pending.commits + reserve.generations > limits.generations ->
        {:error, :journal_limit}

      usage.journal_bytes + pending.encoded_bytes + roll + reserve.bytes > limits.journal_bytes ->
        {:error, :journal_limit}

      usage.index_bytes + pending.index_bytes + reserve.index_bytes > limits.index_bytes ->
        {:error, :index_limit}

      true ->
        :ok
    end
  end

  defp rollover_bytes(limits, usage, pending) do
    offset = Map.get(usage, :chunk_offset, 0)

    if pending.commits > 0 and offset + pending.encoded_bytes + pending.bytes > limits.chunk_bytes,
      do: Map.get(usage, :preamble_bytes, preamble_reserve_bytes()),
      else: 0
  end

  defp duration_exceeded?(nil, _cursor), do: false

  defp duration_exceeded?(seconds, cursor) do
    {rate, divisor} = cursor.stream.sample_rate
    cursor.next_sample * divisor > seconds * rate
  end
end
