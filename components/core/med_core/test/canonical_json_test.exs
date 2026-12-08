defmodule MedEx.CanonicalJSONTest do
  use ExUnit.Case, async: true
  alias MedEx.CanonicalJSON

  test "stable bytes retain Unicode and integers beyond JavaScript precision" do
    metadata = %{"z" => nil, "sample" => "9007199254740993", "label" => "ECG µV\n"}
    expected = "{\"label\":\"ECG µV\\n\",\"sample\":\"9007199254740993\",\"z\":null}"
    assert CanonicalJSON.encode(metadata) == expected
    assert JSON.decode!(expected) == metadata
  end

  test "rejects ambiguous numeric serialization and invalid keys" do
    assert_raise ArgumentError, fn -> CanonicalJSON.encode(%{"value" => 0.1}) end
    assert_raise ArgumentError, fn -> CanonicalJSON.encode(%{"value" => 1}) end
    assert_raise ArgumentError, fn -> CanonicalJSON.encode(%{"μ" => "1"}) end

    assert CanonicalJSON.encode(%{"x" => <<0, 8, 34, 92>>}) ==
             "{\"x\":\"\\u0000\\b\\\"\\\\\"}"

    assert CanonicalJSON.encode(%{
             "b" => [],
             "a" => ["", <<9, 10, 12, 13, 11, 31>>],
             "c" => %{}
           }) == "{\"a\":[\"\",\"\\t\\n\\f\\r\\u000b\\u001f\"],\"b\":[],\"c\":{}}"
  end

  test "explicit object, array, node, depth and byte limits are inclusive" do
    value = %{"a" => ["", true], "b" => %{}}
    bytes = CanonicalJSON.encode(value)
    # root, 2 keys, array, 2 elements, empty object = 7 nodes
    limits = %{
      CanonicalJSON.limits(byte_size(bytes), 7)
      | max_depth: 2,
        max_object_entries: 2,
        max_array_entries: 2
    }

    assert {:ok, ^value} = CanonicalJSON.decode(bytes, limits)

    for {key, smaller} <- [
          max_bytes: byte_size(bytes) - 1,
          max_depth: 1,
          max_object_entries: 1,
          max_array_entries: 1,
          max_nodes: 6
        ] do
      reduced = Map.put(limits, key, smaller)
      assert {:error, :invalid_mej1} = CanonicalJSON.decode(bytes, reduced)
      assert {:error, :mej1_capacity} = CanonicalJSON.decode_evidence(bytes, reduced)
    end
  end

  test "quotes, escaped punctuation and Unicode do not consume extra nodes" do
    value = %{"x" => ["{,}:[]", <<34, 92, 10>>, "µ"]}
    bytes = CanonicalJSON.encode(value)
    assert {:ok, ^value} = CanonicalJSON.decode(bytes, CanonicalJSON.limits(256, 6))
    assert {:error, :invalid_mej1} = CanonicalJSON.decode(bytes, CanonicalJSON.limits(256, 5))
  end

  test "empty containers, malformed grammar and noncanonical duplicates" do
    limits = CanonicalJSON.limits(256, 32)
    assert {:ok, []} = CanonicalJSON.decode("[]", limits)
    assert {:ok, %{}} = CanonicalJSON.decode("{}", limits)

    for bytes <- [
          ~s({"a":null,"a":null}),
          ~s({"b":null,"a":null}),
          "[null,]",
          "[}",
          "[truefalse]",
          "null null",
          "1",
          "[  ]"
        ] do
      assert {:error, :invalid_mej1} = CanonicalJSON.decode(bytes, limits)
      assert {:error, :invalid_mej1} = CanonicalJSON.decode_evidence(bytes, limits)
    end
  end
end
