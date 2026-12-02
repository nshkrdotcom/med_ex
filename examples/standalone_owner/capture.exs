# Invoke from an external installed-package Mix project; no source-tree dependency.
args = Enum.reject(System.argv(), &(&1 == "--"))

{root, input} =
  case args do
    [output] -> {output, Path.join(__DIR__, "fixtures/source.pcm")}
    [output, recorded_input] -> {output, recorded_input}
    _ -> raise "usage: mix run capture.exs -- OUTPUT_ROOT [RECORDED_S16LE_STEREO_INPUT]"
  end

root = Path.expand(root)
if File.exists?(root), do: raise("output root must be new; evidence is never reset")
{:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
{:ok, state} = StandaloneOwner.open(Path.join(root, "attempt"), guard, pending_frames: 2)
{:ok, fd} = File.open(input, [:read, :binary])

read = fn read, current, sequence ->
  # Process only owner checkpoint messages; source ingestion is serial.
  current =
    receive do
      {:owner_checkpoint, token} ->
        {:ok, next} = StandaloneOwner.timer(current, token)
        next
    after
      0 -> current
    end

  case IO.binread(fd, 32) do
    :eof ->
      current

    bytes when is_binary(bytes) and byte_size(bytes) == 32 ->
      {:ok, next} =
        StandaloneOwner.stage(current, StandaloneOwner.frame(current.stream, sequence, bytes))

      read.(read, next, sequence + 1)

    _ ->
      raise "input must contain whole eight-row stereo frames"
  end
end

ready = read.(read, state, 0)
File.close(fd)
{:ok, verified} = StandaloneOwner.close(ready)

expected = %{
  root_owner: guard,
  index_digest: verified.index_digest,
  stream_id: verified.stream.stream_id,
  source_epoch: verified.stream.source_epoch,
  descriptor_ref: verified.stream.descriptor_ref,
  fence: verified.fence,
  journal_id: verified.receipt.journal_id
}

{:ok, index} =
  MedEx.Storage.File.read_verified_index(
    verified.artifact_dir,
    verified.index_digest,
    expected,
    MedEx.RecordingLimits.maximum().index_bytes
  )

for segment <- verified.index.segments do
  {:ok, pcm} = MedEx.Storage.File.read_verified_segment(index, segment.first_sample, expected)
  {:ok, header, pad} = MedEx.Format.Wav.header(:s16le, 2, 250, byte_size(pcm))

  File.write!(Path.join(root, "segment-#{segment.first_sample}.wav"), [header, pcm, pad], [
    :exclusive
  ])
end

{:ok, event} = StandaloneOwner.event_only(verified.stream, <<1, 2, 3>>)
File.write!(Path.join(root, "event-only.mej1"), event, [:exclusive])

File.write!(Path.join(root, "receipt.mej1"), MedEx.Serialization.bytes(verified.receipt), [
  :exclusive
])

IO.puts("standalone_owner verified native_samples=#{verified.receipt.durable_sample}")
# A successful bounded read can return just before its worker exits. Keep the
# lock while its monitor notification is in flight; a busy root is not unknown.
release_deadline = System.monotonic_time(:millisecond) + 5_000

release_root = fn release_root ->
  case StandaloneOwner.RootOwner.stop(guard) do
    :ok ->
      :ok

    {:error, :root_busy} ->
      if System.monotonic_time(:millisecond) < release_deadline do
        Process.sleep(5)
        release_root.(release_root)
      else
        raise "root still has live filesystem workers; stop this VM before recovery"
      end

    _ ->
      raise "root quiescence is unknown; stop this VM before recovery"
  end
end

:ok = release_root.(release_root)
