defmodule MedEx.RecordingPlanTest do
  use ExUnit.Case, async: true
  alias MedEx.CaptureFixture, as: F
  alias MedEx.{RecordingLimits, RecordingPlan, StreamWriter}
  alias MedEx.Storage.Preflight

  test "pure caller preflights keep both actual fence sizes and allocate no path" do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(System.tmp_dir!(), "preflight-no-io-" <> suffix)
    spec = F.spec()

    plans =
      for size <- [32, 96] do
        limits =
          if size == 32 do
            %{
              pending_frames: 16,
              pending_bytes: 262_144,
              max_frame_payload_bytes: 1920,
              frames: 90_000,
              artifact_bytes: 172_800_000,
              journal_bytes: 67_108_864,
              index_bytes: 16_777_216,
              duration_seconds: 1800
            }
          else
            %{max_frame_payload_bytes: spec.capabilities.max_payload_bytes, pending_frames: 16}
          end

        opts = [
          owner: :not_a_pid,
          root_owner: :not_a_pid,
          artifact_dir: path,
          stream: spec,
          fence: String.duplicate("f", size),
          limits: limits
        ]

        assert {:ok, plan} = RecordingPlan.preflight(opts)
        assert {:ok, ^plan} = Preflight.run(opts)
        assert plan.max_frame_payload_bytes == 1920 and plan.max_frame_samples == 960
        refute Elixir.File.exists?(path)
        plan
      end

    [short, long] = plans
    assert long.identity_bytes - short.identity_bytes == 128
    assert long.reserve == short.reserve
  end

  test "public options reject storage-only identity, duplicates and malformed terms" do
    opts = [stream: F.spec(), fence: "f1"]
    assert {:ok, _} = RecordingPlan.preflight(opts)

    for bad <- [
          nil,
          %{},
          [:stream],
          [stream: F.spec(), stream: F.spec(), fence: "f1"],
          opts ++ [journal_id: "private"],
          opts ++ [backend: :other]
        ] do
      assert {:error, :invalid_options} = RecordingPlan.preflight(bad)
    end

    assert {:error, :invalid_descriptor} = RecordingPlan.preflight([])
    assert {:error, :invalid_predecessor} = RecordingPlan.preflight(opts ++ [terminal_only: true])

    assert {:error, :insufficient_budget} =
             RecordingPlan.preflight(opts ++ [limits: %{generations: 4}])

    assert {:error, :profile_message_limit} =
             RecordingPlan.preflight(opts ++ [limits: %{max_frame_payload_bytes: 1919}])
  end

  test "both fence sizes respect exact journal budget boundary and one-byte-short refusal" do
    for size <- [32, 96] do
      opts = [stream: F.spec(), fence: String.duplicate("f", size)]
      minimum = minimum_journal(opts, 1, RecordingLimits.maximum().journal_bytes)
      assert {:ok, _} = RecordingPlan.preflight(opts ++ [limits: %{journal_bytes: minimum}])

      assert {:error, :insufficient_budget} =
               RecordingPlan.preflight(opts ++ [limits: %{journal_bytes: minimum - 1}])
    end
  end

  test "actual storage opens with fresh and prepared private journal identities" do
    fixture = F.root()
    on_exit(fn -> F.cleanup(fixture) end)
    {:ok, writer} = F.start(fixture)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1_000)
    {:ok, receipt} = StreamWriter.checkpoint(writer, "f1", F.effect())
    F.retire(writer)

    {:ok, prefix} =
      MedEx.Storage.File.recover(fixture.dir,
        stream: fixture.spec,
        fence: "f1",
        root_owner: fixture.root_owner,
        known_receipt: receipt
      )

    target = Path.join(fixture.root, "prepared")

    preparation = [
      stream: fixture.spec,
      fence: "f2",
      root_owner: fixture.root_owner,
      predecessor: prefix
    ]

    assert {:error, :admission_expired} =
             MedEx.Storage.File.prepare_successor(
               target,
               Keyword.put(preparation, :admit_by, System.monotonic_time(:millisecond))
             )

    refute File.exists?(target)
    {:ok, prepared} = MedEx.Storage.File.prepare_successor(target, preparation)

    assert {:ok, _} =
             RecordingPlan.preflight(
               F.opts(fixture,
                 artifact_dir: target,
                 fence: "f2",
                 predecessor: prepared,
                 terminal_only: true
               )
             )

    {:ok, successor} =
      F.start(%{fixture | dir: target}, fence: "f2", predecessor: prepared, terminal_only: true)

    assert {:ok, opened} = StreamWriter.receipt(successor, "f2", 1_000)
    assert opened.journal_id == prepared.provenance.prepared_successor.journal_id
    refute opened.journal_id == receipt.journal_id
    # The prepared prefix includes a whole prior index/view. Once adopted, only
    # the live storage view may own that retained recording history.
    state = :sys.get_state(successor)
    refute Map.has_key?(state, :opts)
    refute Map.has_key?(state, :hook)
    refute Map.has_key?(state, :starter)
    assert {:ok, _} = StreamWriter.interrupt(successor, "f2", "source_finished", F.effect())
    F.retire(successor, "f2")
  end

  defp minimum_journal(_opts, low, low), do: low

  defp minimum_journal(opts, low, high) do
    middle = div(low + high, 2)

    case RecordingPlan.preflight(opts ++ [limits: %{journal_bytes: middle}]) do
      {:ok, _} -> minimum_journal(opts, low, middle)
      {:error, :insufficient_budget} -> minimum_journal(opts, middle + 1, high)
    end
  end
end
