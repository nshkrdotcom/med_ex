# credo:disable-for-this-file Credo.Check.Warning.WrongTestFilename
# Run explicitly in the owning project, separate from the native encoder proof:
# mix test test/characterization/port_submit.exs
# This exercises real ERTS refusal, not a mocked Port.command return value.
defmodule MedEx.Opus.PortSubmitCharacterization do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  test "nosuspend refusal is not delivered and the same payload can be retried", %{tmp_dir: dir} do
    include =
      Path.join(to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}/include")

    compiler = System.find_executable(System.get_env("CC", "cc")) || flunk("C compiler missing")
    source = Path.join(__DIR__, "busy_port_driver.c")
    library = Path.join(dir, "medex_busy.so")

    {log, code} =
      System.cmd(
        compiler,
        [
          "-std=c11",
          "-Wall",
          "-Wextra",
          "-Werror",
          "-fPIC",
          "-shared",
          "-I",
          include,
          source,
          "-o",
          library
        ],
        stderr_to_stdout: true
      )

    assert code == 0, log
    assert :ok = :erl_ddll.load_driver(String.to_charlist(dir), ~c"medex_busy")
    port = Port.open({:spawn_driver, ~c"medex_busy"}, [:binary])

    try do
      assert to_string(:erlang.port_control(port, 0, <<>>)) == "0"
      payload = :binary.copy(<<7>>, 1_920)
      started = System.monotonic_time(:microsecond)
      assert Port.command(port, payload, [:nosuspend]) == false
      elapsed = System.monotonic_time(:microsecond) - started
      assert Port.info(port) != nil
      assert to_string(:erlang.port_control(port, 2, <<>>)) == "0"
      refute_receive {^port, {:data, _}}, 20
      assert to_string(:erlang.port_control(port, 1, <<>>)) == "0"
      assert Port.command(port, payload, [:nosuspend])
      assert_receive {^port, {:data, ^payload}}, 1_000
      assert to_string(:erlang.port_control(port, 2, <<>>)) == "1"

      IO.puts(
        "OPUS_BUSY_PORT " <>
          JSON.encode!(%{
            otp: to_string(:erlang.system_info(:otp_release)),
            erts: to_string(:erlang.system_info(:version)),
            elapsed_us: elapsed,
            refused_deliveries: 0,
            accepted_deliveries: 1,
            fixture: "test driver set_busy_port",
            production_encoder: false
          })
      )
    after
      if Port.info(port), do: Port.close(port)
      :ok = :erl_ddll.unload_driver(~c"medex_busy")
    end
  end
end
