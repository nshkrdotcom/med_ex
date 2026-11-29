defmodule MedEx.Storage.Journal do
  @moduledoc false
  alias MedEx.{CanonicalJSON, RecordingLimits, Serialization}
  @max_record RecordingLimits.max_record_bytes()
  @max_generations RecordingLimits.maximum().generations
  @max_bytes RecordingLimits.maximum().journal_bytes
  @zero String.duplicate("0", 64)
  def zero, do: @zero
  def max_bytes, do: @max_bytes

  # Separately authenticate the fixed header. A corrupt length cannot turn a
  # complete record into an apparently incomplete tail.
  def envelope(generation, previous, record) do
    payload = Serialization.bytes(record)

    if byte_size(payload) > @max_record or generation > @max_generations,
      do: throw({:invalid, :journal_limit})

    header =
      <<"MEJ1", byte_size(payload)::32, generation::64,
        Base.decode16!(previous, case: :lower)::binary>>

    check = :crypto.hash(:sha256, ["medex.header.v1", 0, header])
    digest = :crypto.hash(:sha256, ["medex.journal.v1", 0, header, check, payload])
    {[header, check, payload, digest], Base.encode16(digest, case: :lower)}
  end

  def fold(path, initial, apply_record, expected \\ nil) do
    with {:ok, %{type: :regular, size: size}} when size <= @max_bytes <- File.lstat(path),
         true <- expected_size?(size, expected),
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        hash = if is_nil(expected), do: nil, else: :crypto.hash_init(:sha256)
        scan(fd, 1, @zero, 0, initial, apply_record, hash, expected)
      after
        :file.close(fd)
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_journal_file}
    end
  end

  defp expected_size?(_, nil), do: true
  defp expected_size?(size, {size, _}), do: true
  defp expected_size?(_, _), do: false
  defp update_hash(nil, _), do: nil
  defp update_hash(hash, bytes), do: :crypto.hash_update(hash, bytes)
  defp finish(acc, pos, torn, _, nil), do: {:ok, acc, pos, torn}

  defp finish(acc, size, false, hash, {size, expected}) do
    actual = :crypto.hash_final(hash) |> Base.encode16(case: :lower)
    if actual == expected, do: {:ok, acc, size, false}, else: {:error, :object_digest}
  end

  defp finish(_, _, _, _, _), do: {:error, :invalid_frozen_prefix}

  defp scan(fd, gen, prev, pos, acc, apply_record, hash, expected) do
    case :file.read(fd, 80) do
      :eof ->
        finish(acc, pos, false, hash, expected)

      {:ok, short} when byte_size(short) < 80 ->
        # Only a final, incomplete envelope is recoverable.
        n = min(4, byte_size(short))

        if binary_part(short, 0, n) == binary_part("MEJ1", 0, n),
          do: finish(acc, pos, true, hash, expected),
          else: {:error, :journal_magic}

      {:ok,
       <<"MEJ1", length::32, ^gen::64, previous::binary-size(32), check::binary-size(32)>> =
           header}
      when length <= @max_record and gen <= @max_generations ->
        fields = binary_part(header, 0, 48)

        with true <- Base.encode16(previous, case: :lower) == prev,
             true <- :crypto.hash(:sha256, ["medex.header.v1", 0, fields]) == check do
          scan_payload(fd, gen, pos, acc, apply_record, {header, length}, hash, expected)
        else
          false -> {:error, :journal_chain}
        end

      {:ok, _} ->
        {:error, :journal_header}

      error ->
        error
    end
  end

  defp scan_payload(fd, gen, pos, acc, apply_record, {header, length}, hash, expected) do
    case :file.read(fd, length + 32) do
      :eof ->
        finish(acc, pos, true, hash, expected)

      {:ok, tail} when byte_size(tail) < length + 32 ->
        finish(acc, pos, true, hash, expected)

      {:ok, <<payload::binary-size(^length), digest::binary-size(32)>>} ->
        hex = Base.encode16(digest, case: :lower)

        with true <- :crypto.hash(:sha256, ["medex.journal.v1", 0, header, payload]) == digest,
             {:ok, record} <- CanonicalJSON.decode(payload),
             {:ok, next} <- apply_record.(record, gen, hex, acc) do
          scan(
            fd,
            gen + 1,
            hex,
            pos + 112 + length,
            next,
            apply_record,
            update_hash(hash, [header, payload, digest]),
            expected
          )
        else
          false -> {:error, :journal_digest}
          error -> error
        end

      error ->
        error
    end
  end
end
