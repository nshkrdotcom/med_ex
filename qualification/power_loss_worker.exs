case System.argv() do
  [mode, checkout, _root, _nonce, _value] when mode in ["capture", "recover"] ->
    sources =
      for component <- ["med_core", "med_capture"],
          file <- Path.wildcard(Path.join([checkout, "core", component, "lib", "**", "*.ex"])),
          do: file

    {:ok, _} = Application.ensure_all_started(:crypto)
    {:ok, _} = Application.ensure_all_started(:logger)

    case Kernel.ParallelCompiler.compile(sources) do
      {:ok, _modules, []} -> :ok
      other -> raise "SDK source compilation failed or warned: #{inspect(other)}"
    end

    Code.require_file(Path.join(checkout, "core/med_capture/test/support/fixture_helper.exs"))

  _ ->
    raise "expected capture|recover CHECKOUT OWNED_ROOT NONCE CASE|KNOWN_RECEIPT_BASE64"
end

defmodule MedEx.Qualification.PowerLossWorker do
  @moduledoc false
  import Bitwise, only: [band: 2]
  alias MedEx.CaptureFixture, as: Fixture
  alias MedEx.{Receipt, Serialization, StreamWriter}
  alias MedEx.Storage.File, as: Storage

  @hooks %{
    "after_append" => :after_journal_append,
    "after_sync" => :after_journal_sync,
    "roll_preamble_sync" => :after_chunk_preamble_sync,
    "roll_directory_sync" => :after_chunk_directory_sync
  }
  @source_fixed [
    ".tool-versions",
    "qualification/power_loss_fixture.py",
    "qualification/power_loss_worker.exs",
    "qualification/verify_artifact.py",
    "core/med_capture/test/support/fixture_helper.exs"
  ]

  def run([mode, checkout, root, nonce, value]) do
    true = Regex.match?(~r/\A[0-9a-f]{32}\z/, nonce)
    expected = Path.join(["/var/lib/med-ex-power-loss", nonce, "custody"])
    ^expected = Path.expand(root)
    true = File.dir?(root)
    marker = root |> Path.dirname() |> Path.join(".fixture-owner") |> File.read!()
    ^nonce = String.trim(marker)
    {:ok, owner} = MedEx.TestRootOwner.start(root)
    fixture = %{root: root, root_owner: owner, dir: Path.join(root, "f1"), spec: Fixture.spec()}
    identity = %{nonce: nonce, source_sha256: source_fingerprint(checkout)}

    try do
      case mode do
        "capture" -> capture(fixture, value, identity)
        "recover" -> recover(fixture, value, identity)
      end
    after
      if Process.alive?(owner), do: GenServer.stop(owner)
    end
  end

  defp source_fingerprint(checkout) do
    sources =
      for component <- ["med_core", "med_capture"],
          file <- Path.wildcard(Path.join([checkout, "core", component, "lib", "**", "*.ex"])),
          do: Path.relative_to(file, checkout)

    (@source_fixed ++ sources)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn relative ->
      path = Path.join(checkout, relative)
      %{type: :regular, mode: mode} = File.lstat!(path)

      [
        relative,
        <<0>>,
        Serialization.sha256(File.read!(path)),
        <<0>>,
        Integer.to_string(band(mode, 0o111)),
        "\n"
      ]
    end)
    |> IO.iodata_to_binary()
    |> Serialization.sha256()
  end

  defp capture(fixture, case_name, identity) do
    point = Map.fetch!(@hooks, case_name)
    armed = :atomics.new(1, [])

    hook = fn observed ->
      if observed == point and :atomics.get(armed, 1) == 1 do
        emit(identity, %{event: "reached", point: Atom.to_string(point)})

        receive do
          :fixture_must_cut_entire_vm -> raise "the host must cut the VM, not release the writer"
        end
      end

      :ok
    end

    chunk_bytes = if String.starts_with?(case_name, "roll_"), do: 8192, else: 16_777_216
    limits = %{chunk_bytes: chunk_bytes, pending_frames: 1, pending_bytes: 1920}

    {:ok, writer} =
      StreamWriter.start_link_internal(Fixture.opts(fixture, limits: limits), Storage, hook)

    known =
      Enum.reduce(0..1, nil, fn sequence, _previous ->
        {:ok, _staged} = StreamWriter.push(writer, "f1", Fixture.frame(sequence), 5000)
        {:ok, receipt} = StreamWriter.checkpoint(writer, "f1", Fixture.effect(30_000))
        receipt
      end)

    3 = known.journal_generation
    2 = known.durable_sequence
    ["00000001.mec4"] = chunk_names(fixture.dir)

    emit(identity, %{
      event: "known",
      receipt_base64: Base.encode64(Serialization.bytes(known)),
      descriptor_base64: Base.encode64(Serialization.bytes(fixture.spec))
    })

    "arm\n" = IO.gets("")
    :atomics.put(armed, 1, 1)
    {:ok, _staged} = StreamWriter.push(writer, "f1", Fixture.frame(2), 5000)
    result = StreamWriter.checkpoint(writer, "f1", Fixture.effect(1_000_000))
    raise "host did not cut the VM at the required barrier: #{inspect(result)}"
  end

  defp recover(fixture, encoded, identity) do
    {:ok, raw} = Base.decode64(encoded)
    {:ok, known} = Receipt.parse(raw)

    {:ok, prefix} =
      Storage.recover(fixture.dir,
        stream: fixture.spec,
        fence: "f1",
        root_owner: fixture.root_owner,
        known_receipt: known
      )

    false = prefix.terminal_recorded
    false = prefix.sealed
    segments = Enum.sort_by(prefix.provenance.segments, & &1.first_sequence)

    payloads =
      Enum.map(segments, fn segment ->
        "f1" = segment.fence
        path = Path.join(fixture.dir, Storage.chunk_name(segment.chunk))
        {:ok, file} = :file.open(String.to_charlist(path), [:read, :binary, :raw])

        payload =
          try do
            {:ok, bytes} = :file.pread(file, segment.payload_offset, segment.byte_size)
            bytes
          after
            :ok = :file.close(file)
          end

        true = byte_size(payload) == segment.byte_size
        true = Serialization.sha256(payload) == segment.sha256

        expected =
          segment.first_sequence..(segment.next_sequence - 1)
          |> Enum.map(fn sequence -> Fixture.frame(sequence).payload end)
          |> IO.iodata_to_binary()

        ^expected = payload
        payload
      end)

    {:error, {:not_committed, :attempt_exists}} = StreamWriter.start_link(Fixture.opts(fixture))
    native = IO.iodata_to_binary(payloads)
    true = byte_size(native) == prefix.receipt.durable_sequence * 1920

    emit(identity, %{
      event: "recovered",
      receipt: Receipt.to_map(prefix.receipt),
      segments: Enum.map(segments, &Serialization.to_map/1),
      native_sha256: Serialization.sha256(native),
      native_bytes: byte_size(native),
      chunk_names: chunk_names(fixture.dir),
      old_fence_rejected: true,
      torn_tail: prefix.torn_tail,
      terminal_recorded: prefix.terminal_recorded
    })
  end

  defp chunk_names(directory), do: directory |> File.ls!() |> Enum.sort()

  defp emit(identity, value),
    do: IO.puts(["MEDQC\t", JSON.encode_to_iodata!(Map.merge(identity, value))])
end

MedEx.Qualification.PowerLossWorker.run(System.argv())
