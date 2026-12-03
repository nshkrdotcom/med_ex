defmodule MedEx.CanonicalJSON do
  @moduledoc "MEJ1 metadata bytes. Numbers must already be decimal strings."
  @type value :: binary() | boolean() | nil | [value()] | %{binary() => value()}
  @max_array_entries 100_000

  @spec encode(value()) :: binary()
  def encode(value), do: emit(value, <<>>)

  @doc "Accept only exact canonical bytes. Re-encoding also rejects duplicate keys."
  def decode(bytes) when is_binary(bytes) and byte_size(bytes) <= 268_435_456 do
    with true <- bounded_containers?(bytes, [], false, false),
         {:ok, value} <- JSON.decode(bytes),
         true <- encode(value) == bytes do
      {:ok, value}
    else
      _ -> {:error, :invalid_mej1}
    end
  rescue
    ArgumentError -> {:error, :invalid_mej1}
  end

  def decode(_), do: {:error, :invalid_mej1}

  # Bound the current schemas' maximum array cardinality and nesting before JSON
  # allocation. Strings/escapes cannot contribute structural commas or braces.
  # JSON.decode and canonical replay still perform the actual syntax checks.
  defp bounded_containers?(<<>>, [], false, false), do: true
  defp bounded_containers?(<<>>, _, _, _), do: false

  defp bounded_containers?(<<_, rest::binary>>, stack, true, true),
    do: bounded_containers?(rest, stack, true, false)

  defp bounded_containers?(<<92, rest::binary>>, stack, true, false),
    do: bounded_containers?(rest, stack, true, true)

  defp bounded_containers?(<<34, rest::binary>>, stack, quoted, false),
    do: bounded_containers?(rest, stack, not quoted, false)

  defp bounded_containers?(<<char, rest::binary>>, stack, false, false)
       when char in [123, 91] and length(stack) < 16,
       do: bounded_containers?(rest, [{char, 0} | stack], false, false)

  defp bounded_containers?(<<char, _::binary>>, _, false, false) when char in [123, 91], do: false

  defp bounded_containers?(<<44, rest::binary>>, [{91, commas} | stack], false, false)
       when commas < @max_array_entries - 1,
       do: bounded_containers?(rest, [{91, commas + 1} | stack], false, false)

  defp bounded_containers?(<<44, _::binary>>, [{91, _} | _], false, false), do: false

  defp bounded_containers?(<<char, rest::binary>>, [_ | stack], false, false)
       when char in [125, 93],
       do: bounded_containers?(rest, stack, false, false)

  defp bounded_containers?(<<_, rest::binary>>, stack, quoted, false),
    do: bounded_containers?(rest, stack, quoted, false)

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
