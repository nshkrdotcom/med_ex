defmodule MedEx.Storage.Journal do
  @moduledoc false
  alias MedEx.{CanonicalJSON, ContractRules, RecordingLimits, Serialization}
  alias MedEx.Storage.Objects

  @max_meta RecordingLimits.max_record_bytes()
  @max_payload RecordingLimits.maximum().pending_bytes
  @max_generations RecordingLimits.maximum().generations
  @max_chunk 16_777_216
  # Every MEC4 record has 116 envelope bytes and at least one metadata byte.
  @min_record_bytes 117
  @zero String.duplicate("0", 64)
  def zero, do: @zero

  def chunk_name(n) when is_integer(n) and n in 1..99_999_999,
    do: String.pad_leading(Integer.to_string(n), 8, "0") <> ".mec4"

  def envelope(generation, previous, record, payload \\ <<>>) do
    metadata = Serialization.bytes(record)

    unless generation in 1..@max_generations and ContractRules.digest?(previous) and
             byte_size(metadata) in 1..@max_meta and is_binary(payload) and
             byte_size(payload) <= @max_payload,
           do: throw({:invalid, :journal_limit})

    header =
      <<"MEC4", byte_size(metadata)::32, byte_size(payload)::32, generation::64,
        Base.decode16!(previous, case: :lower)::binary>>

    check = :crypto.hash(:sha256, ["medex.chunk.header.v4", 0, header])
    digest = :crypto.hash(:sha256, ["medex.chunk.record.v4", 0, header, check, metadata, payload])
    {[header, check, metadata, payload, digest], hex(digest)}
  end

  def preamble(ordinal, identity, previous \\ nil) do
    previous = previous || origin()
    metadata = Serialization.bytes(identity)

    unless ordinal in 1..99_999_999 and byte_size(metadata) in 1..@max_meta and
             valid_identity?(Serialization.to_map(identity)),
           do: throw({:invalid, :corrupt_chunk_preamble})

    header =
      <<"MEH4", ordinal::32, previous.ordinal::32, previous.size::64, previous.generation::64,
        byte_size(metadata)::32, Base.decode16!(previous.sha256, case: :lower)::binary,
        Base.decode16!(previous.digest, case: :lower)::binary>>

    check = :crypto.hash(:sha256, ["medex.chunk.preamble.v4", 0, header])
    body = :crypto.hash(:sha256, ["medex.chunk.preamble_body.v4", 0, header, check, metadata])
    IO.iodata_to_binary([header, check, metadata, body])
  end

  def origin,
    do: %{ordinal: 0, size: 0, generation: 0, sha256: @zero, digest: @zero}

  # The final chunk may be bounded at an exact predecessor record boundary.
  # Any remaining bytes are preserved and cannot become part of that reference.
  def fold(path, expected, initial, apply_record) do
    with {:ok, %{type: :regular, size: size} = stat} <- File.lstat(path, time: :posix),
         true <- size <= @max_chunk,
         {:ok, change_stamp} <- Objects.change_stamp(path),
         limit = Map.get(expected, :end_offset) || size,
         true <- is_integer(limit) and limit in 0..size,
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        with {:ok, record} <- :file.read_file_info(fd, time: :posix),
             true <-
               Objects.file_stamp(File.Stat.from_record(record)) == Objects.file_stamp(stat),
             result <- read_preamble(fd, expected, limit),
             {:ok, acc, info} <-
               fold_preamble(result, fd, expected, initial, apply_record, limit),
             {:ok, after_record} <- :file.read_file_info(fd, time: :posix),
             true <-
               Objects.file_stamp(File.Stat.from_record(after_record)) ==
                 Objects.file_stamp(stat),
             {:ok, after_stat} <- File.lstat(path, time: :posix),
             true <- Objects.file_stamp(after_stat) == Objects.file_stamp(stat),
             {:ok, ^change_stamp} <- Objects.change_stamp(path) do
          info =
            info
            |> Map.put(:stamp, Objects.file_stamp(stat))
            |> Map.put(:change_stamp, change_stamp)

          {:ok, acc, info}
        else
          false -> {:error, :chunk_changed_during_read}
          error -> error
        end
      after
        # A failed read close is a physical custody failure, not a valid fold.
        # No prefix may escape while the reader's retirement is unproved.
        require_read_close(fd)
      end
    else
      false -> {:error, :invalid_chunk_file}
      {:error, :change_stamp_unavailable} = error -> error
      {:error, :enoent} -> {:error, :missing_chunk}
      {:error, reason} -> {:error, {:read_failed, reason}}
      _ -> {:error, :invalid_chunk_file}
    end
  end

  defp require_read_close(fd) do
    case :file.close(fd) do
      :ok -> :ok
      _ -> System.halt(1)
    end
  rescue
    _ -> System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  defp fold_preamble({:torn, bytes}, _, expected, initial, _, _) do
    if expected.allow_torn and is_nil(Map.get(expected, :end_offset)) do
      {:ok, initial, %{torn_preamble: true, torn_tail: true, bytes: byte_size(bytes)}}
    else
      {:error, :corrupt_chunk_preamble}
    end
  end

  defp fold_preamble({:ok, metadata, bytes}, fd, expected, initial, apply_record, limit) do
    previous = expected.previous || origin()
    hash = :crypto.hash_update(:crypto.hash_init(:sha256), bytes)
    size = byte_size(bytes)

    context = %{
      ordinal: expected.ordinal,
      identity: metadata,
      preamble_bytes: size,
      allow_torn: expected.allow_torn and is_nil(Map.get(expected, :end_offset)),
      limit: limit,
      empty: true
    }

    scan(fd, previous.generation + 1, previous.digest, size, initial, apply_record, hash, context)
  end

  defp fold_preamble(error, _, _, _, _, _), do: error

  defp read_preamble(fd, expected, limit) do
    case read(fd, 128, limit) do
      :eof ->
        {:torn, <<>>}

      {:ok, short} when byte_size(short) < 128 ->
        if magic_prefix?(short, "MEH4"),
          do: {:torn, short},
          else: {:error, :corrupt_chunk_preamble}

      {:ok, <<header::binary-size(96), check::binary-size(32)>>} ->
        decode_preamble(fd, header, check, expected, limit)

      error ->
        error
    end
  end

  defp decode_preamble(fd, header, check, expected, limit) do
    with {:ok, ordinal, previous, length} <- preamble_header(header, check),
         true <-
           ordinal == expected.ordinal and
             previous ==
               Map.take(expected.previous || origin(), [
                 :ordinal,
                 :size,
                 :generation,
                 :sha256,
                 :digest
               ]) do
      read_preamble_body(fd, header, check, expected.identity, length, limit)
    else
      _ -> {:error, :corrupt_chunk_preamble}
    end
  end

  # Shared header parser. Only fold/4 compares the declared hash against an
  # actually computed earlier chunk hash. Layout proof checks declaration and
  # observed extents/trailers, not the bytes of the preceding chunk.
  defp preamble_header(
         <<"MEH4", ordinal::32, previous_ordinal::32, previous_size::64, generation::64,
           length::32, sha::binary-size(32), digest::binary-size(32)>> = header,
         check
       ) do
    if :crypto.hash(:sha256, ["medex.chunk.preamble.v4", 0, header]) == check and
         length in 1..@max_meta do
      {:ok, ordinal,
       %{
         ordinal: previous_ordinal,
         size: previous_size,
         generation: generation,
         sha256: hex(sha),
         digest: hex(digest)
       }, length}
    else
      {:error, :corrupt_chunk_preamble}
    end
  end

  defp preamble_header(_, _), do: {:error, :corrupt_chunk_preamble}

  # Narrow sealed-readiness reader: preamble, optional first identity and final
  # terminal anchor, and last trailer. It never replays or returns a receipt.
  def layout_chunk(path, ordinal, identity, first_record, terminal) do
    with {:ok, %{type: :regular, size: size} = stat} <-
           layout_read(File.lstat(path, time: :posix)),
         true <- size in 1..@max_chunk,
         {:ok, fd} <- layout_read(:file.open(path, [:raw, :binary, :read])) do
      try do
        stamp = Objects.file_stamp(stat)

        with {:ok, record} <- layout_read(:file.read_file_info(fd, time: :posix)),
             true <- Objects.file_stamp(File.Stat.from_record(record)) == stamp,
             {:ok, <<header::binary-size(96), check::binary-size(32)>>} <-
               layout_read(:file.read(fd, 128)),
             {:ok, ^ordinal, previous, length} <- preamble_header(header, check),
             {:ok, _, bytes} <- read_preamble_body(fd, header, check, identity, length, size),
             preamble_size = byte_size(bytes),
             true <- size >= preamble_size + @min_record_bytes,
             {:ok, identity_end, identity_digest} <-
               layout_identity(fd, first_record, preamble_size, size),
             {:ok, terminal_start} <-
               layout_terminal(
                 fd,
                 terminal,
                 previous,
                 preamble_size,
                 identity_end,
                 identity_digest,
                 size
               ),
             {:ok, <<trailer::binary-size(32)>>} <- layout_read(:file.pread(fd, size - 32, 32)),
             {:ok, after_record} <- layout_read(:file.read_file_info(fd, time: :posix)),
             true <- Objects.file_stamp(File.Stat.from_record(after_record)) == stamp,
             {:ok, after_stat} <- layout_read(File.lstat(path, time: :posix)),
             true <- Objects.file_stamp(after_stat) == stamp do
          {:ok,
           %{
             ordinal: ordinal,
             size: size,
             previous: previous,
             trailer: hex(trailer),
             first_record_end: identity_end,
             record_end: terminal_start
           }}
        else
          {:error, {:read_failed, _}} = error -> error
          _ -> {:error, :sealed_layout_changed}
        end
      after
        require_read_close(fd)
      end
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :sealed_layout_changed}
    end
  end

  defp layout_identity(_fd, nil, start, _size), do: {:ok, start, nil}

  defp layout_identity(fd, metadata, start, size) do
    length = 116 + byte_size(Serialization.bytes(metadata))

    with true <- start + length <= size,
         {:ok, previous, digest} <- layout_anchor(fd, start, 1, metadata),
         true <- previous == @zero do
      {:ok, start + length, digest}
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :sealed_layout_changed}
    end
  end

  defp layout_terminal(_fd, nil, _previous, _preamble, _identity_end, _digest, size),
    do: {:ok, size}

  defp layout_terminal(
         fd,
         {generation, digest, metadata},
         previous,
         preamble,
         identity_end,
         identity_digest,
         size
       ) do
    start = size - 116 - byte_size(Serialization.bytes(metadata))

    # Both anchors are authenticated. When they are adjacent, the intervening
    # chain is known exactly; do not accept a claimed generation gap or an
    # unrelated digest. Otherwise this is deliberately only a layout proof.
    {prior_end, prior_generation, expected_digest} =
      if is_nil(identity_digest),
        do: {preamble, previous.generation, previous.digest},
        else: {identity_end, 1, identity_digest}

    with true <- start >= prior_end,
         {:ok, prior_digest, ^digest} <- layout_anchor(fd, start, generation, metadata),
         true <-
           if(start == prior_end,
             do: generation == prior_generation + 1 and prior_digest == expected_digest,
             else:
               generation > prior_generation + 1 and
                 generation - prior_generation - 1 <=
                   div(start - prior_end, @min_record_bytes)
           ) do
      {:ok, start}
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :sealed_layout_changed}
    end
  end

  defp layout_anchor(fd, offset, generation, record) do
    metadata = Serialization.bytes(record)
    length = byte_size(metadata)

    with {:ok,
          <<"MEC4", ^length::32, 0::32, ^generation::64, raw_previous::binary-size(32),
            _::binary>> = actual} <- layout_read(:file.pread(fd, offset, 116 + length)),
         previous = hex(raw_previous),
         {envelope, digest} = envelope(generation, previous, record),
         true <- actual == IO.iodata_to_binary(envelope) do
      {:ok, previous, digest}
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :sealed_layout_changed}
    end
  end

  defp layout_read({:error, :enoent}), do: {:error, :sealed_layout_changed}
  defp layout_read({:error, reason}), do: {:error, {:read_failed, reason}}
  defp layout_read(result), do: result

  defp read_preamble_body(fd, header, check, expected, length, limit) do
    case read(fd, length + 32, limit - 128) do
      {:ok, <<metadata::binary-size(^length), checksum::binary-size(32)>>} ->
        decode_preamble_body(header, check, metadata, checksum, expected)

      :eof ->
        {:torn, <<header::binary, check::binary>>}

      {:ok, short} ->
        {:torn, <<header::binary, check::binary, short::binary>>}

      error ->
        error
    end
  end

  defp decode_preamble_body(header, check, metadata, checksum, expected) do
    with true <-
           :crypto.hash(:sha256, ["medex.chunk.preamble_body.v4", 0, header, check, metadata]) ==
             checksum,
         {:ok, identity} <- CanonicalJSON.decode(metadata, CanonicalJSON.limits(@max_meta, 7)),
         true <- valid_identity?(identity) and identity_matches?(identity, expected) do
      {:ok, identity, <<header::binary, check::binary, metadata::binary, checksum::binary>>}
    else
      _ -> {:error, :corrupt_chunk_preamble}
    end
  end

  defp valid_identity?(%{"fence" => fence, "journal_id" => id, "stream_id" => stream} = value)
       when map_size(value) == 3,
       do: ContractRules.path_id?(fence) and ContractRules.id?(id) and ContractRules.id?(stream)

  defp valid_identity?(_), do: false

  defp identity_matches?(actual, expected) do
    Enum.all?(expected, fn {key, value} ->
      is_nil(value) or actual[to_string(key)] == value
    end)
  end

  defp scan(fd, gen, previous, pos, acc, apply_record, hash, context) do
    case read(fd, 84, context.limit - pos) do
      :eof ->
        finish(acc, gen - 1, previous, pos, false, hash, context)

      {:ok, short} when byte_size(short) < 84 ->
        if magic_prefix?(short, "MEC4") and context.allow_torn,
          do: finish(acc, gen - 1, previous, pos, true, hash, context),
          else: {:error, :journal_header}

      {:ok, <<header::binary-size(52), check::binary-size(32)>>} ->
        with <<"MEC4", meta_len::32, payload_len::32, ^gen::64, raw_previous::binary-size(32)>> <-
               header,
             true <- gen in 1..@max_generations and hex(raw_previous) == previous,
             true <- :crypto.hash(:sha256, ["medex.chunk.header.v4", 0, header]) == check,
             true <- meta_len in 1..@max_meta and payload_len <= @max_payload do
          scan_record(
            fd,
            {gen, previous, pos},
            acc,
            apply_record,
            hash,
            context,
            {header, check, meta_len, payload_len}
          )
        else
          _ -> {:error, :journal_header}
        end

      error ->
        error
    end
  end

  defp scan_record(
         fd,
         {gen, previous, pos},
         acc,
         fun,
         hash,
         context,
         {header, check, meta_len, payload_len}
       ) do
    length = meta_len + payload_len + 32

    case read(fd, length, context.limit - pos - 84) do
      {:ok,
       <<metadata::binary-size(^meta_len), payload::binary-size(^payload_len),
         digest::binary-size(32)>>} ->
        encoded_bytes = 116 + meta_len + payload_len

        position = %{
          fence: context.identity["fence"],
          chunk: context.ordinal,
          record_offset: pos,
          payload_offset: pos + 84 + meta_len,
          payload: payload,
          preamble: context.identity,
          metadata_bytes: meta_len,
          encoded_bytes: encoded_bytes
        }

        parts = [header, check, metadata, payload]

        with {:ok, record} <- authenticate_record(parts, digest),
             digest_text = hex(digest),
             {:ok, next} <- fun.(record, gen, digest_text, position, acc) do
          scan(
            fd,
            gen + 1,
            digest_text,
            pos + encoded_bytes,
            next,
            fun,
            :crypto.hash_update(hash, [parts, digest]),
            %{context | empty: false}
          )
        end

      :eof ->
        incomplete_record(acc, gen, previous, pos, hash, context)

      {:ok, _short} ->
        incomplete_record(acc, gen, previous, pos, hash, context)

      error ->
        error
    end
  end

  defp authenticate_record([_, _, metadata, payload] = parts, digest) do
    with true <- :crypto.hash(:sha256, ["medex.chunk.record.v4", 0, parts]) == digest,
         {:ok, record} <- CanonicalJSON.decode(metadata, CanonicalJSON.limits(@max_meta, 32_712)),
         true <- record["type"] == "group" == (payload != <<>>) do
      {:ok, record}
    else
      false -> {:error, :journal_digest}
      error -> error
    end
  end

  defp incomplete_record(acc, gen, previous, pos, hash, context) do
    if context.allow_torn,
      do: finish(acc, gen - 1, previous, pos, true, hash, context),
      else: {:error, :missing_committed_record}
  end

  defp finish(acc, generation, digest, pos, torn, hash, context) do
    {:ok, acc,
     %{
       ordinal: context.ordinal,
       size: pos,
       end_offset: pos,
       generation: generation,
       digest: digest,
       sha256: hex(:crypto.hash_final(hash)),
       torn_tail: torn,
       torn_preamble: false,
       empty: context.empty,
       preamble_bytes: context.preamble_bytes,
       identity: context.identity
     }}
  end

  defp read(_, _, left) when left <= 0, do: :eof

  defp read(fd, wanted, left) do
    case :file.read(fd, min(wanted, left)) do
      {:error, reason} -> {:error, {:read_failed, reason}}
      result -> result
    end
  end

  defp magic_prefix?(bytes, magic) do
    count = min(byte_size(bytes), byte_size(magic))
    binary_part(bytes, 0, count) == binary_part(magic, 0, count)
  end

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
end
