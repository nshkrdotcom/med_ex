defmodule MedEx.Storage.Preflight do
  @moduledoc false
  alias MedEx.{ContractRules, Receipt, RecordingLimits, Serialization, StreamSpec}
  alias MedEx.Storage.{Records, RecoveredPrefix}

  def run(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         :ok <- StreamSpec.validate(opts[:stream]),
         true <- ContractRules.id?(opts[:fence]),
         {:ok, limits} <- RecordingLimits.new(opts[:limits] || %{}),
         true <- is_boolean(Keyword.get(opts, :terminal_only, false)),
         {:ok, prior} <- predecessor(opts[:predecessor], opts[:stream], opts[:fence]),
         {:ok, selected, sample_count} <- payload(opts[:stream], limits),
         {:ok, plan} <-
           budget(opts, %{limits | max_frame_payload_bytes: selected}, sample_count, prior) do
      {:ok, plan}
    else
      false -> {:error, :invalid_writer_options}
      {:error, _} = error -> error
      _ -> {:error, :invalid_writer_options}
    end
  rescue
    _ in [ArgumentError, KeyError, BadMapError, FunctionClauseError, ArithmeticError] ->
      {:error, :invalid_writer_options}
  end

  def run(_), do: {:error, :invalid_writer_options}

  defp payload(stream, limits) do
    width = length(stream.channels) * StreamSpec.bytes_per_value(stream.encoding)

    n =
      min(
        stream.capabilities.max_frame_samples,
        div(min(stream.capabilities.max_payload_bytes, 65_536), width)
      )

    promised = n * width
    selected = div(limits.max_frame_payload_bytes, width) * width

    cond do
      n < 1 -> {:error, :profile_message_limit}
      promised > selected -> {:error, :profile_message_limit}
      promised > limits.pending_bytes -> {:error, :credit_limit}
      true -> {:ok, promised, n}
    end
  end

  defp predecessor(nil, _, _),
    do:
      {:ok,
       %{
         typed: nil,
         generations: 0,
         bytes: 0,
         frames: 0,
         raw_bytes: 0,
         spans: 0,
         index_bytes: 0,
         depth: 0
       }}

  defp predecessor(
         %RecoveredPrefix{stream: stream, receipt: receipt, provenance: p} = prefix,
         stream,
         fence
       )
       when map_size(prefix) == 13 do
    with {:ok, ^receipt} <- Receipt.parse(receipt),
         true <- fence != receipt.fence and p[:scope] == :full_journal,
         true <- Receipt.exact_prefix?(receipt, p[:receipt]),
         true <-
           is_boolean(prefix.terminal_recorded) and
             (not prefix.terminal_recorded or
                match?(%MedEx.StreamIndex{terminal: :interrupted}, prefix.index)),
         true <- is_map(p[:prefixes]),
         true <-
           Enum.all?(
             [
               :complete_journal_bytes,
               :aggregate_generations,
               :journal_bytes,
               :raw_bytes,
               :frame_count,
               :span_count,
               :index_bytes
             ],
             &(is_integer(p[&1]) and p[&1] >= 0)
           ) do
      # The exact frozen key is obtained from bytes during import. Its encoded
      # width is fixed; structural preflight need not read or hash any file.
      typed = %{
        prefix: String.duplicate("f", 64) <> ".prefix",
        size: p.complete_journal_bytes,
        receipt: receipt
      }

      {:ok,
       %{
         typed: typed,
         generations: p.aggregate_generations,
         bytes: p.journal_bytes,
         frames: p.frame_count,
         raw_bytes: p.raw_bytes,
         spans: p.span_count,
         index_bytes: p.index_bytes,
         depth: map_size(p.prefixes) + 1
       }}
    else
      _ -> {:error, :invalid_predecessor}
    end
  end

  defp predecessor(_, _, _), do: {:error, :invalid_predecessor}

  defp budget(opts, limits, samples, prior) do
    stream = opts[:stream]
    terminal_only = Keyword.get(opts, :terminal_only, false)
    journal_id = Keyword.get(opts, :journal_id, String.duplicate("f", 32))
    identity = identity(stream, opts[:fence], journal_id, prior.typed)
    identity_body = byte_size(Serialization.bytes(identity))
    identity_bytes = identity_body + RecordingLimits.envelope_bytes()
    future = future_identity_bytes(stream)
    terminal = RecordingLimits.terminal_reserve_bytes()

    reserve =
      if terminal_only,
        do: %{bytes: terminal, generations: 1, spans: 1, index_bytes: 3 * terminal + 4096},
        else: %{
          bytes: 2 * terminal + future,
          generations: 3,
          spans: 2,
          index_bytes: 3 * (2 * terminal + future) + 8192
        }

    one = one_frame(stream, limits.max_frame_payload_bytes, samples)
    operation = if terminal_only, do: 0, else: one + RecordingLimits.envelope_bytes()
    own_index = byte_size(Serialization.bytes(stream)) + 4096 + 3 * identity_body

    cond do
      not ContractRules.id?(journal_id) ->
        {:error, :identity_limit}

      terminal_only and is_nil(prior.typed) ->
        {:error, :invalid_predecessor}

      identity_body > RecordingLimits.max_record_bytes() or
          future - RecordingLimits.envelope_bytes() > RecordingLimits.max_record_bytes() ->
        {:error, :identity_limit}

      one > RecordingLimits.max_record_bytes() ->
        {:error, :profile_message_limit}

      prior.depth + if(terminal_only, do: 0, else: 1) > limits.predecessor_depth ->
        {:error, :insufficient_budget}

      prior.generations + if(terminal_only, do: 2, else: 5) > limits.generations ->
        {:error, :insufficient_budget}

      prior.bytes + identity_bytes + operation + reserve.bytes > limits.journal_bytes ->
        {:error, :insufficient_budget}

      prior.index_bytes + own_index + 8192 + reserve.index_bytes > limits.index_bytes ->
        {:error, :insufficient_budget}

      prior.spans + reserve.spans + if(terminal_only, do: 0, else: 1) > limits.spans ->
        {:error, :insufficient_budget}

      not terminal_only and
          (prior.frames >= limits.frames or
             prior.raw_bytes + limits.max_frame_payload_bytes > limits.artifact_bytes) ->
        {:error, :insufficient_budget}

      true ->
        {:ok,
         %{
           stream: stream,
           limits: limits,
           max_frame_payload_bytes: limits.max_frame_payload_bytes,
           max_frame_samples: samples,
           identity_bytes: identity_bytes,
           closure_reserve_bytes: reserve.bytes,
           index_reserve_bytes: reserve.index_bytes,
           reserve: reserve,
           terminal_only: terminal_only,
           predecessor_depth: prior.depth
         }}
    end
  end

  def identity(stream, fence, journal_id, predecessor),
    do: %{
      type: "identity",
      schema: "medex.journal.v3",
      stream: stream,
      fence: fence,
      journal_id: journal_id,
      predecessor: predecessor
    }

  defp future_identity_bytes(stream) do
    id = String.duplicate(<<0>>, 256)
    max = 0xFFFFFFFFFFFFFFFF

    receipt = %Receipt{
      stream_id: stream.stream_id,
      source_epoch: stream.source_epoch,
      descriptor_ref: stream.descriptor_ref,
      fence: id,
      journal_id: id,
      journal_generation: RecordingLimits.maximum().generations,
      journal_digest: String.duplicate("f", 64),
      durable_sequence: max,
      durable_sample: max
    }

    RecordingLimits.encoded_record_bytes(
      identity(stream, id, id, %{
        prefix: String.duplicate("f", 64) <> ".prefix",
        size: RecordingLimits.maximum().journal_bytes,
        receipt: receipt
      })
    )
  end

  defp one_frame(stream, bytes, count) do
    max = 0xFFFFFFFFFFFFFFFF
    # No maximum payload allocation is needed to size canonical metadata.
    frame = %MedEx.SampleFrame{
      stream_id: stream.stream_id,
      descriptor_ref: stream.descriptor_ref,
      source_epoch: stream.source_epoch,
      sequence: max - 1,
      first_sample: max - count,
      sample_count: count,
      config_epoch: 0xFFFFFFFE,
      payload: <<>>
    }

    metadata = %{
      sequence: frame.sequence,
      first_sample: frame.first_sample,
      sample_count: count,
      fingerprint: String.duplicate("f", 64),
      payload_sha256: String.duplicate("f", 64)
    }

    group = Records.stage_frame(Records.empty_group(), frame, metadata)
    # Decimal byte_size has at most six digits at the structural group maximum.
    group.encoded_bytes + byte_size(Integer.to_string(bytes)) - 1
  end
end
