defmodule MedEx.CheckpointSchedule do
  @moduledoc "Pure oldest-group scheduling. Owners create and cancel their own one-shot timers."
  @enforce_keys [:interval_ms]
  defstruct @enforce_keys ++ [generation: 0, token: nil, oldest_pending_mono: nil, deadline: nil]
  @type t :: %__MODULE__{}

  @spec new(pos_integer()) :: {:ok, t()} | {:error, :invalid_interval}
  def new(interval) when is_integer(interval) and interval > 0,
    do: {:ok, %__MODULE__{interval_ms: interval}}

  def new(_), do: {:error, :invalid_interval}

  @spec plan(t(), MedEx.Staged.t() | map(), integer(), boolean()) ::
          {:idle | :due | {:at, integer(), pos_integer()}, t()} | {:error, :invalid_schedule}
  def plan(%__MODULE__{} = schedule, %{pending_operations: 0}, now, pressure)
      when is_integer(now) and is_boolean(pressure),
      do: {:idle, %{schedule | token: nil, oldest_pending_mono: nil, deadline: nil}}

  def plan(
        %__MODULE__{} = schedule,
        %{pending_operations: count, oldest_pending_mono: oldest, pressure?: pressure},
        now,
        drain
      )
      when is_integer(count) and count > 0 and is_integer(oldest) and is_integer(now) and
             is_boolean(pressure) and is_boolean(drain) do
    next = schedule_oldest(schedule, oldest)

    decision =
      if pressure or drain or now >= next.deadline,
        do: :due,
        else: {:at, next.deadline, next.token}

    {decision, next}
  end

  def plan(_, _, _, _), do: {:error, :invalid_schedule}

  defp schedule_oldest(%__MODULE__{token: nil} = schedule, oldest) do
    generation = schedule.generation + 1

    %{
      schedule
      | generation: generation,
        token: generation,
        oldest_pending_mono: oldest,
        deadline: oldest + schedule.interval_ms
    }
  end

  defp schedule_oldest(schedule, _oldest), do: schedule

  @spec matches?(t(), term()) :: boolean()
  def matches?(%__MODULE__{token: token}, candidate), do: not is_nil(token) and token == candidate
end
