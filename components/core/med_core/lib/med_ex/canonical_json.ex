defmodule MedEx.CanonicalJSON do
  @moduledoc "MEJ1 metadata bytes. Numbers must already be decimal strings."
  @type value :: binary() | boolean() | nil | [value()] | %{binary() => value()}
  @maximum_bytes 268_435_456
  @maximum_entries 100_000

  @type limits :: %{
          max_bytes: pos_integer(),
          max_depth: pos_integer(),
          max_array_entries: pos_integer(),
          max_object_entries: pos_integer(),
          max_nodes: pos_integer()
        }

  @spec encode(value()) :: binary()
  def encode(value), do: emit(value, <<>>)

  @doc "Construct explicit limits within the MEJ1 representation ceiling."
  @spec limits(pos_integer(), pos_integer()) :: limits()
  def limits(max_bytes, max_nodes) do
    %{
      max_bytes: max_bytes,
      max_depth: 16,
      max_array_entries: @maximum_entries,
      max_object_entries: @maximum_entries,
      max_nodes: max_nodes
    }
  end

  @doc "Accept only exact canonical bytes within caller-selected structural limits."
  @spec decode(binary(), limits()) :: {:ok, value()} | {:error, :invalid_mej1}
  def decode(bytes, limits) do
    case decode_evidence(bytes, limits) do
      {:error, :mej1_capacity} -> {:error, :invalid_mej1}
      result -> result
    end
  end

  @doc "Decode historical evidence without mistaking an exhausted inspection bound for invalid bytes."
  @spec decode_evidence(binary(), limits()) ::
          {:ok, value()} | {:error, :invalid_mej1 | :mej1_capacity}
  def decode_evidence(bytes, limits) when is_binary(bytes) do
    with true <- valid_limits?(limits),
         :ok <- if(byte_size(bytes) <= limits.max_bytes, do: :ok, else: :capacity),
         true <- scan(bytes, [], 0, limits.max_nodes, limits),
         {:ok, value} <- JSON.decode(bytes),
         true <- encode(value) == bytes do
      {:ok, value}
    else
      :capacity -> {:error, :mej1_capacity}
      _ -> {:error, :invalid_mej1}
    end
  rescue
    ArgumentError -> {:error, :invalid_mej1}
  end

  def decode_evidence(_, _), do: {:error, :invalid_mej1}

  defp valid_limits?(
         %{
           max_bytes: bytes,
           max_depth: depth,
           max_array_entries: arrays,
           max_object_entries: objects,
           max_nodes: nodes
         } = limits
       ) do
    map_size(limits) == 5 and
      in_range?(bytes, 1..@maximum_bytes) and
      in_range?(depth, 1..16) and
      in_range?(arrays, 1..@maximum_entries) and
      in_range?(objects, 1..@maximum_entries) and
      is_integer(nodes) and nodes > 0
  end

  defp valid_limits?(_), do: false

  defp in_range?(value, range), do: is_integer(value) and value in range

  # Count one node for each value/container and each object key. For valid JSON,
  # a nonempty container has exactly one more entry than its separator count.
  # Quotes and escapes are consumed by a separate tail-recursive scanner.
  # JSON.decode and exact replay reject malformed grammar and duplicate keys.
  # MEJ1 has no unquoted numbers or whitespace, so reject these before allocation.
  defp scan(<<>>, [], 0, _, _), do: true
  defp scan(<<>>, _, _, _, _), do: false

  defp scan(<<34, rest::binary>>, stack, depth, nodes, limits) when nodes > 0,
    do: scan_string(rest, stack, depth, nodes - 1, limits)

  defp scan(<<char, rest::binary>>, stack, depth, nodes, limits)
       when char in [123, 91] and nodes > 0 and depth < limits.max_depth do
    entries = if char == 123, do: limits.max_object_entries, else: limits.max_array_entries
    scan(rest, [{char, entries - 1} | stack], depth + 1, nodes - 1, limits)
  end

  defp scan(<<44, rest::binary>>, [{char, remaining} | stack], depth, nodes, limits)
       when remaining > 0,
       do: scan(rest, [{char, remaining - 1} | stack], depth, nodes, limits)

  defp scan(<<125, rest::binary>>, [{123, _} | stack], depth, nodes, limits),
    do: scan(rest, stack, depth - 1, nodes, limits)

  defp scan(<<93, rest::binary>>, [{91, _} | stack], depth, nodes, limits),
    do: scan(rest, stack, depth - 1, nodes, limits)

  defp scan(<<58, rest::binary>>, [{123, _} | _] = stack, depth, nodes, limits),
    do: scan(rest, stack, depth, nodes, limits)

  defp scan(<<"true", rest::binary>>, stack, depth, nodes, limits) when nodes > 0,
    do: scan(rest, stack, depth, nodes - 1, limits)

  defp scan(<<"false", rest::binary>>, stack, depth, nodes, limits) when nodes > 0,
    do: scan(rest, stack, depth, nodes - 1, limits)

  defp scan(<<"null", rest::binary>>, stack, depth, nodes, limits) when nodes > 0,
    do: scan(rest, stack, depth, nodes - 1, limits)

  # A stopped scan has not examined the remaining bytes. It proves neither
  # validity nor corruption, even if a later byte would be invalid.
  defp scan(<<char, _::binary>>, _, depth, nodes, limits)
       when char in [123, 91] and (nodes == 0 or depth >= limits.max_depth),
       do: :capacity

  defp scan(<<34, _::binary>>, _, _, 0, _), do: :capacity
  defp scan(<<"true", _::binary>>, _, _, 0, _), do: :capacity
  defp scan(<<"false", _::binary>>, _, _, 0, _), do: :capacity
  defp scan(<<"null", _::binary>>, _, _, 0, _), do: :capacity
  defp scan(<<44, _::binary>>, [{_, 0} | _], _, _, _), do: :capacity
  defp scan(_, _, _, _, _), do: false

  defp scan_string(<<92, _, rest::binary>>, stack, depth, nodes, limits),
    do: scan_string(rest, stack, depth, nodes, limits)

  defp scan_string(<<34, rest::binary>>, stack, depth, nodes, limits),
    do: scan(rest, stack, depth, nodes, limits)

  defp scan_string(<<char, rest::binary>>, stack, depth, nodes, limits)
       when char >= 32 and char != 92,
       do: scan_string(rest, stack, depth, nodes, limits)

  defp scan_string(_, _, _, _, _), do: false

  defp emit(nil, acc), do: <<acc::binary, "null">>
  defp emit(true, acc), do: <<acc::binary, "true">>
  defp emit(false, acc), do: <<acc::binary, "false">>
  defp emit("", acc), do: <<acc::binary, "\"\"">>

  defp emit(value, acc) when is_binary(value) do
    unless String.valid?(value), do: raise(ArgumentError, "invalid UTF-8")
    acc = escape_bytes(value, value, 0, 0, <<acc::binary, 34>>)
    <<acc::binary, 34>>
  end

  defp emit([], acc), do: <<acc::binary, "[]">>

  defp emit([head | tail], acc) do
    emit_tail(tail, emit(head, <<acc::binary, 91>>))
  end

  defp emit(value, acc) when is_map(value) and not is_struct(value) do
    case :lists.keysort(1, Map.to_list(value)) do
      [] ->
        <<acc::binary, "{}">>

      [{key, item} | rest] ->
        emit_fields(rest, emit_field(key, item, <<acc::binary, 123>>))
    end
  end

  defp emit(_, _),
    do: raise(ArgumentError, "MEJ1 accepts strings, booleans, null, arrays and objects")

  defp emit_tail([], acc), do: <<acc::binary, 93>>
  defp emit_tail(["" | tail], acc), do: emit_tail(tail, <<acc::binary, ",\"\"">>)
  defp emit_tail([head | tail], acc), do: emit_tail(tail, emit(head, <<acc::binary, 44>>))

  defp emit_fields([], acc), do: <<acc::binary, 125>>

  defp emit_fields([{key, item} | rest], acc),
    do: emit_fields(rest, emit_field(key, item, <<acc::binary, 44>>))

  defp emit_field(key, item, acc) do
    unless valid_key?(key),
      do: raise(ArgumentError, "MEJ1 object keys must be ASCII identifiers")

    emit(item, <<acc::binary, 34, key::binary, "\":">>)
  end

  defp valid_key?(<<c, rest::binary>>)
       when c in ?A..?Z or c in ?a..?z or c in ?0..?9 or c in [?_, ?., ?:, ?-],
       do: valid_key_rest?(rest)

  defp valid_key?(_), do: false

  defp valid_key_rest?(<<>>), do: true

  defp valid_key_rest?(<<c, rest::binary>>)
       when c in ?A..?Z or c in ?a..?z or c in ?0..?9 or c in [?_, ?., ?:, ?-],
       do: valid_key_rest?(rest)

  defp valid_key_rest?(_), do: false

  defp escape_bytes(<<>>, orig, 0, _len, acc), do: <<acc::binary, orig::binary>>
  defp escape_bytes(<<>>, _orig, _start, 0, acc), do: acc

  defp escape_bytes(<<>>, orig, start, len, acc),
    do: <<acc::binary, binary_part(orig, start, len)::binary>>

  defp escape_bytes(<<b, rest::binary>>, orig, start, len, acc)
       when b < 32 or b == 34 or b == 92 do
    acc =
      if len == 0 do
        <<acc::binary, escape(b)::binary>>
      else
        <<acc::binary, binary_part(orig, start, len)::binary, escape(b)::binary>>
      end

    escape_bytes(rest, orig, start + len + 1, 0, acc)
  end

  defp escape_bytes(<<_, rest::binary>>, orig, start, len, acc),
    do: escape_bytes(rest, orig, start, len + 1, acc)

  defp escape(34), do: "\\\""
  defp escape(92), do: "\\\\"
  defp escape(8), do: "\\b"
  defp escape(12), do: "\\f"
  defp escape(10), do: "\\n"
  defp escape(13), do: "\\r"
  defp escape(9), do: "\\t"

  for cp <- 0..31, cp not in [8, 9, 10, 12, 13] do
    hex = "\\u" <> String.pad_leading(String.downcase(Integer.to_string(cp, 16)), 4, "0")
    defp escape(unquote(cp)), do: unquote(hex)
  end
end
