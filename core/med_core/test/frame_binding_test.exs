defmodule MedEx.FrameBindingTest do
  use ExUnit.Case, async: true
  alias MedEx.{SampleFrame, Serialization, StreamSpec}
  alias MedEx.Wire.FrameV1

  defp spec do
    {:ok, spec} =
      __DIR__
      |> Path.join("fixtures/current_format/golden/descriptor.mej1")
      |> File.read!()
      |> Serialization.stream_spec()

    spec
  end

  defp frame do
    %FrameV1{
      stream_number: 3,
      source_epoch: 7,
      config_epoch: :unknown,
      sequence: 0,
      first_sample: 0,
      sample_count: 1,
      payload: <<0, 1, 128>>
    }
  end

  test "bind preserves native payload and full unsigned SDK coordinates" do
    s = spec()

    for config <- [0, :unknown, 0xFFFFFFFE],
        first <- [0, 0x8000000000000000, 0xFFFFFFFFFFFFFFFE] do
      f = %{frame() | config_epoch: config, sequence: 0xFFFFFFFFFFFFFFFF, first_sample: first}
      assert {:ok, encoded} = FrameV1.encode(f)
      assert {:ok, decoded} = FrameV1.decode(encoded)
      assert {:ok, sample} = FrameV1.bind(decoded, 3, s)
      assert sample.payload == f.payload and sample.first_sample == first
      assert sample.sequence == f.sequence and sample.config_epoch == config
      assert :ok = SampleFrame.validate(sample, s)
    end
  end

  test "wire shape, expected handle and descriptor guards have explicit precedence" do
    f = frame()
    s = spec()
    malformed = f |> Map.delete(:payload) |> Map.put(:other, <<0, 1, 128>>)

    for bad <- [
          nil,
          %{},
          Map.from_struct(f),
          Map.put(f, :extra, true),
          malformed,
          %{f | config_epoch: 0xFFFFFFFF},
          %{f | first_sample: 0xFFFFFFFFFFFFFFFF},
          %{f | sample_count: 0},
          %{f | payload: <<>>}
        ] do
      assert {:error, :invalid_wire_frame} = FrameV1.bind(bad, -1, nil)
    end

    for number <- [-1, 0x100000000, nil, 2, 3.0] do
      assert {:error, :unbound_handle} = FrameV1.bind(f, number, nil)
    end

    for bad <- [
          nil,
          %{},
          Map.from_struct(s),
          Map.put(s, :extra, nil),
          s |> Map.delete(:channels) |> Map.put(:other, []),
          s |> Map.delete(:modality) |> Map.put(:other, nil),
          %{s | channels: []},
          %{s | channels: [hd(s.channels) | :bad]},
          %{s | channels: List.duplicate(hd(s.channels), 33)},
          %{s | encoding: :float32},
          %{s | stream_id: nil},
          %{s | capabilities: %{max_frame_samples: 0, max_payload_bytes: 3}},
          %{s | capabilities: %{max_frame_samples: 1, max_payload_bytes: 65_537}}
        ] do
      assert {:error, :invalid_descriptor} = FrameV1.bind(f, 3, bad)
    end
  end

  test "bound errors retain epoch, sample count, payload and stride distinctions" do
    f = frame()
    s = spec()
    assert {:error, :descriptor_mismatch} = FrameV1.bind(%{f | source_epoch: 8}, 3, s)
    assert {:error, :invalid_sample_count} = FrameV1.bind(%{f | sample_count: 101}, 3, s)
    assert {:error, :payload_limit} = FrameV1.bind(%{f | payload: :binary.copy(<<0>>, 301)}, 3, s)
    assert {:error, :stride_mismatch} = FrameV1.bind(%{f | payload: <<0, 1>>}, 3, s)
  end

  test "the bound batch never recomputes descriptor identity" do
    s = spec()
    assert :ok = StreamSpec.validate(s)
    parent = self()

    worker =
      spawn(fn ->
        receive do
          :run ->
            for n <- 0..99 do
              {:ok, _} = FrameV1.bind(%{frame() | sequence: n, first_sample: n}, 3, s)
            end

            send(parent, :batch_done)

            receive do
              :stop -> :ok
            end

          :stop ->
            :ok
        end
      end)

    session = :trace.session_create(__MODULE__, self(), [])

    try do
      1 = :trace.function(session, {Serialization, :descriptor_ref, 1}, true, [:local])
      1 = :trace.process(session, worker, true, [:call])
      send(worker, :run)
      assert_receive :batch_done
      delivered = :trace.delivered(session, worker)
      assert_receive {:trace_delivered, ^worker, ^delivered}
      refute_received {:trace, ^worker, :call, {Serialization, :descriptor_ref, _}}
    after
      :trace.session_destroy(session)
      send(worker, :stop)
    end
  end
end
