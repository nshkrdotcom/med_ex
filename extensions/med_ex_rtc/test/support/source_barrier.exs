defmodule MedEx.RTC.SourceBarrier do
  @moduledoc false
  @key {__MODULE__, :armed}

  def with_source(path, substitutions, fun) do
    {MedEx.RTC.Provider, original, filename} = :code.get_object_code(MedEx.RTC.Provider)
    source = File.read!(path)

    patched =
      Enum.reduce(substitutions, source, fn {needle, replacement}, source ->
        if length(:binary.matches(source, needle)) != 1,
          do: raise("RTC fault anchor must occur exactly once: #{inspect(needle)}")

        String.replace(source, needle, replacement, global: false)
      end)

    previous = Code.compiler_options()
    Code.compiler_options(ignore_module_conflict: true)

    try do
      {MedEx.RTC.Provider, beam} =
        patched |> Code.compile_string(path) |> List.keyfind(MedEx.RTC.Provider, 0)

      IO.puts(
        "RTC_FAULT_BUILD " <>
          JSON.encode!(%{
            source_sha256: sha(source),
            instrumented_source_sha256: sha(patched),
            instrumented_beam_sha256: sha(beam),
            classification: "instrumented-test-build",
            unchanged_installed_candidate: false
          })
      )

      fun.()
    after
      :persistent_term.erase(@key)
      {:module, MedEx.RTC.Provider} = :code.load_binary(MedEx.RTC.Provider, filename, original)
      Code.compiler_options(ignore_module_conflict: previous.ignore_module_conflict)
    end
  end

  def arm(point, owner \\ :initializer),
    do:
      :persistent_term.put(@key, Map.put(:persistent_term.get(@key, %{}), point, {owner, self()}))

  def before_call(point, value, fun) do
    case Map.get(:persistent_term.get(@key, %{}), point) do
      {owner, controller} when owner == self() or owner == :initializer ->
        token = make_ref()
        send(controller, {:rtc_barrier, self(), point, token, value})

        receive do
          {:rtc_continue, ^token} -> :ok
        after
          20_000 -> exit({:rtc_barrier_not_released, point})
        end

      _ ->
        :ok
    end

    fun.()
  end

  # A mailbox fault, not a fabricated close outcome: consume the real matching
  # monitor message at this exact injection point, leaving the production second
  # receive without its proof. Independent test monitors still observe the exit.
  def withhold_down(pc, monitor, result) do
    case Map.get(:persistent_term.get(@key, %{}), :withhold_down) do
      {owner, controller} when owner == self() ->
        receive do
          {:DOWN, ^monitor, :process, ^pc, reason} ->
            send(controller, {:rtc_down_withheld, self(), pc, reason})
        after
          1_000 -> exit(:required_pc_down_not_observed_by_fault_fixture)
        end

      _ ->
        :ok
    end

    result
  end

  def record(scenario, values),
    do: IO.puts("RTC_FAULT " <> JSON.encode!(%{scenario: scenario, measured: values}))

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
