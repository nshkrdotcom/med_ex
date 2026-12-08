defmodule MedEx.RootAuthorityTest.Host do
  use GenServer
  def init(state), do: {:ok, state}
  def handle_call({:reply, reply}, _, state), do: {:reply, :ok, %{state | reply: reply}}

  def handle_call({operation, path}, {caller, _}, state)
      when operation == :med_ex_root_ownership do
    send(state.test, {:authority_request, operation, caller, path})
    if state.reply == :block, do: {:noreply, state}, else: {:reply, state.reply, state}
  end

  def handle_call({:med_ex_begin_consumer, _path, scope, :read, _parent}, {caller, _}, state) do
    send(state.test, {:admitted, scope, caller})

    case Map.get(state, :begin_status, :active) do
      :absent -> {:noreply, Map.merge(state, %{scope: scope, caller: caller, status: :absent})}
      status -> {:noreply, Map.merge(state, %{scope: scope, caller: caller, status: status})}
    end
  end

  def handle_call(
        {:med_ex_finish_consumer, scope, :completed},
        {caller, _},
        %{scope: scope, caller: caller, status: :active, refuse_first_finish: true} = state
      ) do
    send(state.test, {:finish_unapplied, scope, caller})
    {:noreply, %{state | refuse_first_finish: false}}
  end

  def handle_call(
        {:med_ex_finish_consumer, scope, :completed},
        {caller, _},
        %{scope: scope, caller: caller, status: :active} = state
      ) do
    send(state.test, {:retired, scope, caller})
    {:noreply, %{state | status: {:retired, :completed}}}
  end

  def handle_call(
        {:med_ex_consumer_status, scope},
        {caller, _},
        %{scope: scope, caller: caller} = state
      ),
      do: {:reply, state.status, state}
end

defmodule MedEx.RootAuthorityTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.RootAuthority

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "root-authority-" <> suffix)
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    proof = %{root: root, token: make_ref()}

    {:ok, owner} =
      GenServer.start(MedEx.RootAuthorityTest.Host, %{test: self(), reply: {:ok, proof}})

    on_exit(fn ->
      if Process.alive?(owner), do: GenServer.stop(owner)
      File.rm_rf!(root)
    end)

    %{root: root, proof: proof, owner: owner}
  end

  test "actual caller and exact proof-only requests", f do
    caller = self()
    path = Path.join(f.root, "not-yet-created")
    assert {:ok, proof} = RootAuthority.request(f.owner, path)
    assert proof == f.proof
    assert_receive {:authority_request, :med_ex_root_ownership, ^caller, ^path}
    assert {:ok, ^proof} = RootAuthority.request(f.owner, path)
    assert_receive {:authority_request, :med_ex_root_ownership, ^caller, ^path}
    assert :ok = RootAuthority.check(f.owner, path, proof)
    assert_receive {:authority_request, :med_ex_root_ownership, ^caller, ^path}
    refute File.exists?(path)
  end

  test "lost begin and finish replies use exact owner and outcome readback", f do
    caller = self()
    assert {:ok, scope} = RootAuthority.begin_consumer(f.owner, f.root, f.proof, :read)
    assert_receive {:admitted, ^scope, ^caller}
    assert :ok = RootAuthority.finish_consumer(f.owner, scope, :completed)
    assert_receive {:retired, ^scope, ^caller}
  end

  test "lost finish before mutation retries only the exact active scope", f do
    {:ok, owner} =
      GenServer.start(MedEx.RootAuthorityTest.Host, %{
        test: self(),
        reply: {:ok, f.proof},
        refuse_first_finish: true
      })

    on_exit(fn -> if Process.alive?(owner), do: GenServer.stop(owner) end)
    caller = self()
    assert {:ok, scope} = RootAuthority.begin_consumer(owner, f.root, f.proof, :read)
    assert_receive {:admitted, ^scope, ^caller}
    assert :ok = RootAuthority.finish_consumer(owner, scope, :completed)
    assert_receive {:finish_unapplied, ^scope, ^caller}
    assert_receive {:retired, ^scope, ^caller}
    refute_receive {:retired, ^scope, ^caller}
  end

  test "malformed expected proof is rejected before contacting owner", f do
    for bad <- [
          nil,
          %{},
          Map.put(f.proof, :extra, true),
          %{f.proof | token: nil},
          %{f.proof | root: f.root <> "/"},
          %{f.proof | root: f.root <> "/."}
        ] do
      assert {:error, :root_ownership_lost} = RootAuthority.check(f.owner, f.root, bad)
    end

    refute_receive {:authority_request, _, _, _}
  end

  test "denial, noncanonical roots and extra raw proof fields fail closed", f do
    for reply <- [
          nil,
          {:error, :denied},
          {:ok, Map.put(f.proof, :extra, true)},
          {:ok, %{f.proof | token: 1}},
          {:ok, %{f.proof | root: "."}},
          {:ok, %{f.proof | root: f.root <> "/"}},
          {:ok, %{f.proof | root: f.root <> "/."}}
        ] do
      :ok = GenServer.call(f.owner, {:reply, reply})
      assert {:error, :untrusted_root} = RootAuthority.request(f.owner, f.root)
    end
  end

  test "path spelling, siblings, symlinks and writable roots cannot acquire authority", f do
    for path <- [f.root <> "/", f.root <> "/.", f.root <> "/../other", f.root <> "-sibling", "."] do
      assert {:error, :untrusted_root} = RootAuthority.request(f.owner, path)
    end

    link = Path.join(f.root, "link")
    File.ln_s!(f.root, link)
    assert {:error, :untrusted_root} = RootAuthority.request(f.owner, Path.join(link, "child"))
    File.chmod!(f.root, 0o777)
    assert {:error, :untrusted_root} = RootAuthority.request(f.owner, f.root)
    File.chmod!(f.root, 0o700)
  end

  test "changed token never matches a prior capability", f do
    :ok = GenServer.call(f.owner, {:reply, {:ok, %{f.proof | token: make_ref()}}})
    assert {:error, :root_ownership_lost} = RootAuthority.check(f.owner, f.root, f.proof)
  end

  test "invalid, dead, remote and unavailable owners retain distinct outcomes", f do
    assert {:error, :root_owner_required} = RootAuthority.request(nil, f.root)
    assert {:error, :root_owner_required} = RootAuthority.request(f.owner, nil)
    dead = spawn(fn -> :ok end)
    monitor = Process.monitor(dead)
    assert_receive {:DOWN, ^monitor, :process, ^dead, _}
    assert {:error, :untrusted_root} = RootAuthority.request(dead, f.root)
    remote_node = "authority-test@invalid"

    remote =
      :erlang.binary_to_term(
        <<131, 103, 100, byte_size(remote_node)::16, remote_node::binary, 0::32, 0::32, 0>>
      )

    assert {:error, :untrusted_root} = RootAuthority.request(remote, f.root)

    :ok = GenServer.call(f.owner, {:reply, :block})
    started = System.monotonic_time(:millisecond)
    assert {:error, :root_owner_unavailable} = RootAuthority.request(f.owner, f.root)
    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  test "lost begin reply whose readback is absent fails closed without scope admission", f do
    {:ok, owner} =
      GenServer.start(MedEx.RootAuthorityTest.Host, %{
        test: self(),
        reply: {:ok, f.proof},
        begin_status: :absent
      })

    on_exit(fn -> if Process.alive?(owner), do: GenServer.stop(owner) end)

    assert {:error, :root_scope_unavailable} =
             RootAuthority.begin_consumer(owner, f.root, f.proof, :read)
  end
end
