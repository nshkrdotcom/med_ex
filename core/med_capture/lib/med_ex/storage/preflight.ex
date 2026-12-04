defmodule MedEx.Storage.Preflight do
  @moduledoc false
  alias MedEx.{ContractRules, Receipt, RecordingLimits, Serialization, StreamSpec}
  alias MedEx.Storage.{Records, RecoveredPrefix}

  def run(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         :ok <- StreamSpec.validate(opts[:stream]),
         true <- ContractRules.path_id?(opts[:fence]),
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
    end
  rescue
    _ in [ArgumentError, KeyError, BadMapError, FunctionClauseError, ArithmeticError] ->
      {:error, :invalid_writer_options}
  end

  def run(_), do: {:error, :invalid_writer_options}

  defp payload(stream, limits) do
    width = length(stream.channels) * MedEx.SignalFormat.bytes_per_value(stream.encoding)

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
         true <- is_map(p[:attempts]),
         true <-
           Enum.all?(
             [
               :chunk,
               :end_offset,
               :aggregate_generations,
               :journal_bytes,
               :raw_bytes,
               :frame_count,
               :span_count,
               :index_bytes
             ],
             &(is_integer(p[&1]) and p[&1] >= 0)
           ) do
      typed = %{
        fence: receipt.fence,
        journal_id: receipt.journal_id,
        chunk: p.chunk,
        end_offset: p.end_offset,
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
         depth: map_size(p.attempts) + 1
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
    preamble = RecordingLimits.preamble_bytes(opts[:fence], journal_id, stream.stream_id)
    identity_bytes = identity_body + RecordingLimits.envelope_bytes() + preamble
    future = future_identity_bytes(stream)
    terminal = RecordingLimits.terminal_reserve_bytes()

    reserve = closure_reserve(terminal_only, terminal, future)
    one = one_frame(stream, limits.max_frame_payload_bytes, samples)
    own_index = byte_size(Serialization.bytes(stream)) + 4096 + 3 * identity_body

    with :ok <- check_identity(journal_id, identity_body, future, terminal_only, prior),
         :ok <- check_frame_record(one),
         :ok <- check_chunk_capacity(limits, preamble, identity_bytes, one),
         :ok <-
           check_capacity(
             limits,
             prior,
             reserve,
             {identity_bytes, one, own_index},
             terminal_only
           ) do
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

  defp closure_reserve(true, terminal, _future),
    do: %{bytes: terminal, generations: 1, spans: 1, index_bytes: 3 * terminal + 4096}

  defp closure_reserve(false, terminal, future) do
    bytes = 2 * terminal + future
    %{bytes: bytes, generations: 3, spans: 2, index_bytes: 3 * bytes + 8192}
  end

  defp check_identity(id, body, future, terminal_only, prior) do
    maximum = RecordingLimits.max_record_bytes()

    cond do
      not ContractRules.id?(id) ->
        {:error, :identity_limit}

      terminal_only and is_nil(prior.typed) ->
        {:error, :invalid_predecessor}

      body > maximum or
          future - RecordingLimits.envelope_bytes() - RecordingLimits.preamble_reserve_bytes() >
            maximum ->
        {:error, :identity_limit}

      true ->
        :ok
    end
  end

  defp check_frame_record(bytes) do
    if bytes <= RecordingLimits.max_record_bytes(),
      do: :ok,
      else: {:error, :profile_message_limit}
  end

  defp check_capacity(limits, prior, reserve, {identity_bytes, one, own_index}, terminal_only) do
    sample_record = if terminal_only, do: 0, else: one + RecordingLimits.envelope_bytes()
    source = if terminal_only, do: 0, else: 1
    generations = if terminal_only, do: 2, else: 5

    totals = [
      {prior.depth + source, limits.predecessor_depth},
      {prior.generations + generations, limits.generations},
      {prior.bytes + identity_bytes + sample_record + reserve.bytes, limits.journal_bytes},
      {prior.index_bytes + own_index + 8192 + reserve.index_bytes, limits.index_bytes},
      {prior.spans + reserve.spans + source, limits.spans}
    ]

    if Enum.all?(totals, fn {used, limit} -> used <= limit end) and
         source_capacity?(terminal_only, prior, limits),
       do: :ok,
       else: {:error, :insufficient_budget}
  end

  defp source_capacity?(true, _prior, _limits), do: true

  defp source_capacity?(false, prior, limits),
    do:
      prior.frames < limits.frames and
        prior.raw_bytes + limits.max_frame_payload_bytes <= limits.artifact_bytes

  def identity(stream, fence, journal_id, predecessor),
    do: %{
      type: "identity",
      schema: "medex.journal.v4",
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
        fence: id,
        journal_id: id,
        chunk: 99_999_999,
        end_offset: RecordingLimits.maximum().chunk_bytes,
        receipt: receipt
      })
    ) + RecordingLimits.preamble_reserve_bytes()
  end

  defp check_chunk_capacity(limits, preamble, identity, one) do
    maximum_group =
      preamble + RecordingLimits.envelope_bytes() + limits.pending_bytes +
        min(RecordingLimits.max_record_bytes(), one * limits.pending_frames)

    if limits.chunk_bytes >=
         max(
           identity,
           max(
             maximum_group,
             RecordingLimits.terminal_reserve_bytes()
           )
         ), do: :ok, else: {:error, :chunk_limit}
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
