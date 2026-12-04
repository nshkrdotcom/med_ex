defmodule MedEx.StorageENOSPCTest do
  # The configured ext4 fixture is a shared physical volume exhausted by each test.
  use ExUnit.Case, async: false
  alias MedEx.CaptureFixture, as: F
  alias MedEx.{Receipt, StreamWriter}
  alias MedEx.Storage.File, as: Store
  alias MedEx.Storage.{Objects, Records}
  @moduletag :enospc
  @moduletag timeout: 120_000
  @marker ".med-ex-enospc-fixture.json"

  setup do
    assert :os.type() == {:unix, :linux}
    mount = System.fetch_env!("MED_EX_ENOSPC_ROOT") |> Path.expand()
    assert Path.type(System.fetch_env!("MED_EX_ENOSPC_ROOT")) == :absolute
    assert {:ok, %{uid: uid}} = File.stat("/proc/self")
    assert {:ok, %{type: :directory, uid: ^uid, mode: mode}} = File.lstat(mount)
    assert Bitwise.band(mode, 0o022) == 0
    assert {:ok, %{type: :regular, uid: ^uid, size: size}} = File.lstat(Path.join(mount, @marker))
    assert size in 1..4096
    marker = File.read!(Path.join(mount, @marker)) |> JSON.decode!()
    assert Enum.sort(Map.keys(marker)) == Enum.sort(~w(schema mount source max_fill_bytes))
    assert marker["schema"] == "medex.enospc_fixture.v2" and marker["mount"] == mount

    assert is_integer(marker["max_fill_bytes"]) and
             marker["max_fill_bytes"] in 1_048_576..1_073_741_824

    assert is_binary(marker["source"]) and
             Regex.match?(~r/\A\/dev\/loop[0-9]+\z/, marker["source"])

    {json, 0} =
      System.cmd("findmnt", ["--json", "--target", mount, "--output", "FSTYPE,SOURCE,TARGET"],
        stderr_to_stdout: true
      )

    assert %{"filesystems" => [%{"fstype" => "ext4", "source" => source, "target" => ^mount}]} =
             JSON.decode!(json)

    assert source == marker["source"]

    {block_size, 0} =
      System.cmd("stat", ["--file-system", "--format=%S", mount], stderr_to_stdout: true)

    assert String.trim(block_size) == "4096"
    # A marker is not enough: require the exact dedicated loop mount and a clean
    # fixture inventory, so no ordinary service/shared filesystem can be filled.
    assert Enum.all?(File.ls!(mount), &(&1 in [@marker, "lost+found"]))
    case_root = Path.join(mount, "med-ex-case-#{System.unique_integer([:positive])}")
    {:ok, guard} = MedEx.TestRootOwner.start(case_root)
    Process.unlink(guard)

    fixture = %{
      root: case_root,
      root_owner: guard,
      dir: Path.join(case_root, "f1"),
      spec: F.spec(),
      filler: Path.join(case_root, "filler"),
      fill_limit: marker["max_fill_bytes"]
    }

    on_exit(fn -> F.cleanup(fixture) end)
    fixture
  end

  test "real chunk ENOSPC gives an unknown result and preserves the known prefix",
       f do
    {:ok, writer} = F.start(f)
    {:ok, before} = StreamWriter.receipt(writer, "f1", 1000)

    for sequence <- 0..15,
        do: assert({:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1000))

    :ok = exhaust(f)
    monitor = Process.monitor(writer)

    assert {:error, {:unknown, :enospc}} =
             StreamWriter.checkpoint(writer, "f1", F.effect(30_000))

    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
    release_space(f)

    assert {:ok, %{receipt: ^before, terminal_recorded: false}} =
             F.recover(f, known_receipt: before)
  end

  test "real chunk ENOSPC at admission retires and leaves no fictitious receipt", f do
    test = self()

    Process.put({StreamWriter, :fault_hook}, fn
      :before_checkpoint_admission ->
        :ok = exhaust(f)
        send(test, :volume_full_before_append)
        :ok

      _ ->
        :ok
    end)

    {:ok, writer} = F.start(f)
    {:ok, before} = StreamWriter.receipt(writer, "f1", 1000)
    # The record includes inline samples and must require a new filesystem block.
    group =
      Enum.reduce(0..15, Records.empty_group(), fn sequence, group ->
        frame = F.frame(sequence)
        Records.stage_frame(group, frame, Records.frame_metadata(frame))
      end)

    {:ok, record, payload, _} = Records.assemble(group)
    assert MedEx.RecordingLimits.encoded_record_bytes(record) + byte_size(payload) > 4096

    for sequence <- 0..15,
        do: assert({:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1000))

    monitor = Process.monitor(writer)
    assert {:error, {:unknown, :enospc}} = StreamWriter.checkpoint(writer, "f1", F.effect(30_000))
    assert_receive :volume_full_before_append
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
    release_space(f)

    assert {:ok, %{receipt: ^before, terminal_recorded: false}} =
             F.recover(f, known_receipt: before)

    assert File.exists?(Path.join(f.dir, "00000001.mec4"))
  end

  test "real index byte ENOSPC retains terminal truth and reconciliation installs once", f do
    assert_index_enospc(f, fn ->
      :ok = exhaust(f)
      fn -> release_space(f) end
    end)
  end

  test "real index inode ENOSPC retains terminal truth despite free blocks", f do
    assert_index_enospc(f, fn ->
      exhaust_fixture_inodes!(f)
      fn -> File.rm_rf!(f.filler) end
    end)
  end

  test "rollover inode exhaustion preserves the known prefix across a fresh BEAM", f do
    {:ok, writer} =
      F.start(f, limits: %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1})

    for sequence <- 0..1 do
      assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1_000)
      assert {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    end

    assert {:ok, before} = StreamWriter.receipt(writer, "f1", 1_000)
    existing = Path.join(f.dir, "00000001.mec4")
    bytes = File.read!(existing)
    exhaust_fixture_inodes!(f)

    monitor = Process.monitor(writer)
    assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(2), 1_000)
    assert {:error, {:unknown, :enospc}} = StreamWriter.checkpoint(writer, "f1", F.effect())
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2_000
    assert File.read!(existing) == bytes
    refute File.exists?(Path.join(f.dir, "00000002.mec4"))

    evidence =
      Path.join(
        System.tmp_dir!(),
        "medex-rollover-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(evidence)
    File.chmod!(evidence, 0o700)
    copy = Path.join(evidence, "f1")
    File.cp_r!(f.dir, copy)
    File.chmod!(copy, 0o500)
    chunk = Path.join(copy, "00000001.mec4")
    File.chmod!(chunk, 0o400)
    File.rm_rf!(f.filler)
    receipt = MedEx.Serialization.bytes(before)
    File.write!(Path.join(evidence, "known-receipt.mej1"), receipt)
    IO.puts("Retained rollover recovery fixture: #{evidence}")

    assert {^receipt, 0} = recover_in_fresh_vm(evidence, receipt)
    assert File.read!(chunk) == bytes
  end

  defp recover_in_fresh_vm(root, receipt) do
    elixir = System.find_executable("elixir") || flunk("Elixir executable required")

    paths = Enum.map([MedEx.Receipt, StreamWriter], &Path.dirname(to_string(:code.which(&1))))

    fixture = Path.expand("support/fixture_helper.exs", __DIR__)

    script = """
    [fixture, root, receipt] = System.argv()
    Code.require_file(fixture)
    {:ok, _} = Application.ensure_all_started(:crypto)
    {:ok, owner} = MedEx.TestRootOwner.start(root)
    {:ok, prefix} = MedEx.Storage.File.recover(Path.join(root, "f1"),
      stream: MedEx.CaptureFixture.spec(), fence: "f1", root_owner: owner, known_receipt: receipt)
    true = prefix.provenance.chunk == 1 and not prefix.torn_tail
    :ok = GenServer.stop(owner)
    IO.write(MedEx.Serialization.bytes(prefix.receipt))
    """

    System.cmd(
      elixir,
      ["--erl", "+S 2:2"] ++
        Enum.flat_map(paths, &["-pa", &1]) ++
        ["-e", script, "--", fixture, root, receipt],
      stderr_to_stdout: true
    )
  end

  defp exhaust_fixture_inodes!(f) do
    File.mkdir!(f.filler)
    assert :ok = exhaust_inodes(f.filler, 0)
    {output, 0} = System.cmd("stat", ["--file-system", "--format=%a %d", f.root])
    [free_blocks, free_inodes] = output |> String.split() |> Enum.map(&String.to_integer/1)
    assert free_blocks > 0 and free_inodes == 0
  end

  defp assert_index_enospc(f, exhaust) do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, before} = StreamWriter.checkpoint(writer, "f1", F.effect(5000))
    {:ok, _closed} = StreamWriter.finish(writer, "f1", F.effect(5000))
    release = exhaust.()

    assert {:error, _} =
             Store.reconcile_terminal(f.dir,
               stream: f.spec,
               fence: "f1",
               root_owner: f.root_owner
             )

    release.()
    assert {:ok, prefix} = F.recover(f, known_receipt: before)
    assert prefix.terminal_recorded and prefix.index_status == :absent and not prefix.sealed
    assert :ok = Receipt.committed_successor(before, prefix.receipt, prefix.cursor)
    opts = [stream: f.spec, fence: "f1", root_owner: f.root_owner]
    assert {:ok, sealed} = Store.reconcile_terminal(f.dir, opts)
    assert {:ok, ^sealed} = Store.reconcile_terminal(f.dir, opts)
    assert sealed.receipt == prefix.receipt and sealed.index_status == :installed
  end

  defp exhaust_inodes(_, 65_536), do: flunk("owned fixture did not exhaust its inode budget")

  defp exhaust_inodes(dir, n) do
    case File.write(Path.join(dir, Integer.to_string(n)), "", [:exclusive]) do
      :ok -> exhaust_inodes(dir, n + 1)
      {:error, :enospc} -> :ok
      error -> flunk("fixture inode allocation failed: #{inspect(error)}")
    end
  end

  defp exhaust(f) do
    {:ok, fd} = :file.open(f.filler, [:raw, :binary, :write, :exclusive])

    try do
      block = :binary.copy(<<0>>, 1_048_576)
      fill(fd, block, f.fill_limit)
    after
      :file.close(fd)
    end
  end

  defp fill(_, _, left) when left <= 0,
    do: flunk("selected fixture did not reach ENOSPC within its declared fill bound")

  defp fill(fd, block, left) do
    bytes = min(byte_size(block), left)

    case :file.write(fd, binary_part(block, 0, bytes)) do
      :ok ->
        fill(fd, block, left - bytes)

      {:error, :enospc} ->
        # A large failed write can leave a small free tail; exhaust it too.
        finish_fill(fd, :binary.copy(<<0>>, 4096), 256)

      other ->
        flunk("fixture fill did not produce ENOSPC: #{inspect(other)}")
    end
  end

  defp finish_fill(_, _, 0), do: flunk("fixture retained unexpected free blocks after ENOSPC")

  defp finish_fill(fd, block, left) do
    case :file.write(fd, block) do
      :ok ->
        finish_fill(fd, block, left - 1)

      {:error, :enospc} ->
        assert :file.sync(fd) in [:ok, {:error, :enospc}]
        :ok

      other ->
        flunk("fixture final fill failed: #{inspect(other)}")
    end
  end

  defp release_space(f) do
    File.rm!(f.filler)
    :ok = Objects.sync_directory(f.root)
  end
end
