defmodule MedEx.ClockAlign.Estimate do
  @moduledoc false
  @enforce_keys [
    :algorithm,
    :generation,
    :valid_device_us,
    :probe_span_us,
    :holdover_rate,
    :vertices,
    :probes,
    :policy
  ]
  defstruct @enforce_keys
  @opaque t :: %__MODULE__{}
end

defmodule MedEx.ClockAlign do
  @moduledoc """
  Exact affine clock bounds from supplied rate and timestamp-error qualifications.

  Times are already normalized to microseconds. A rational is an integer or
  `{numerator, positive_denominator}`. Policy supplies positive `a_min/a_max`,
  combined timestamp/model `epsilon_us`, explicit host/device `generation`,
  `host_now_us`, `max_probe_age_us`, inclusive `valid_device_us`, and nonnegative
  `holdover_rate` (extra host microseconds per device microsecond outside the
  observed span). Zero holdover rate explicitly assumes no additional wander.

  These bounds/validity assumptions must come from caller qualification; this
  solver cannot establish them. Epsilon must already cover device timestamp
  error in host units. Probes contain `generation, h1, d2, d3, h4` with integer
  timestamps. Foreign, malformed or stale input fails; the caller supplies at most 64 probes; the 65th is refused before sorting. Retained inputs preserve provenance.

  An anchor supplies generation, sample_index, device_us, period_min_us,
  period_max_us and error_us. Its error covers acquisition/quantization in device
  units; its period interval must hold over the requested samples. Stream/epoch
  ownership and hardware evidence are caller contracts, never inferred here.
  """

  import Bitwise
  @max_input 0xFFFFFFFFFFFFFFFF
  @max_arithmetic (1 <<< 4096) - 1

  def fit(probes, policy), do: guarded(fn -> fit_bounded(probes, policy) end)
  defp fit_bounded([], _policy), do: {:unavailable, :no_probes}

  defp fit_bounded(probes, policy) when is_list(probes) and is_map(policy) do
    with :ok <- bounded_probes(probes, 64),
         :ok <- check_policy(policy),
         :ok <- check_probes(probes, policy) do
      probes = Enum.sort_by(probes, &{&1.h4, &1.h1, &1.d2, &1.d3})

      first = hd(probes)
      amin = q(policy.a_min)
      amax = q(policy.a_max)
      eps = q(policy.epsilon_us)
      lower = fn a -> sub(sub(q(first.h1), eps), mul(a, q(first.d2))) end
      upper = fn a -> sub(add(q(first.h4), eps), mul(a, q(first.d3))) end
      bmin = minq(lower.(amin), lower.(amax))
      bmax = maxq(upper.(amin), upper.(amax))

      rectangle =
        if le?(bmin, bmax),
          do: [{amin, bmin}, {amax, bmin}, {amax, bmax}, {amin, bmax}],
          else: []

      vertices =
        Enum.reduce(probes, rectangle, fn probe, polygon ->
          polygon
          |> clip({q(-probe.d2), q(-1), sub(eps, q(probe.h1))})
          |> clip({q(probe.d3), q(1), add(q(probe.h4), eps)})
        end)

      if vertices == [] do
        {:unavailable, :contradictory_probes}
      else
        {:ok,
         %MedEx.ClockAlign.Estimate{
           algorithm: "affine_polytope_v1",
           generation: policy.generation,
           valid_device_us: policy.valid_device_us,
           probe_span_us:
             {Enum.min(Enum.map(probes, & &1.d2)), Enum.max(Enum.map(probes, & &1.d3))},
           holdover_rate: q(policy.holdover_rate),
           vertices: vertices,
           probes: probes,
           policy: policy
         }}
      end
    end
  end

  defp fit_bounded(_probes, _policy), do: {:unavailable, :invalid_input}

  def at_device_time(estimate, query), do: guarded(fn -> device_query(estimate, query) end)

  defp device_query(
         %MedEx.ClockAlign.Estimate{generation: generation} = estimate,
         %{generation: requested, device_us: time} = query
       )
       when map_size(query) == 2 do
    cond do
      requested != generation -> {:unavailable, :generation_mismatch}
      not rational?(time) -> {:unavailable, :invalid_device_time}
      true -> bounds(estimate, q(time), q(time))
    end
  end

  defp device_query(_estimate, _query), do: {:unavailable, :invalid_query}

  def interval(estimate, anchor, index),
    do: guarded(fn -> anchor_query(estimate, anchor, index) end)

  defp anchor_query(
         %MedEx.ClockAlign.Estimate{generation: generation} = estimate,
         %{generation: requested} = anchor,
         index
       ) do
    cond do
      requested != generation ->
        {:unavailable, :generation_mismatch}

      not valid_anchor?(anchor, index) ->
        {:unavailable, :invalid_anchor}

      true ->
        delta = q(index - anchor.sample_index)
        left = mul(delta, q(anchor.period_min_us))
        right = mul(delta, q(anchor.period_max_us))
        low = sub(add(q(anchor.device_us), minq(left, right)), q(anchor.error_us))
        high = add(add(q(anchor.device_us), maxq(left, right)), q(anchor.error_us))
        bounds(estimate, low, high)
    end
  end

  defp anchor_query(_estimate, _anchor, _index), do: {:unavailable, :invalid_anchor}

  defp bounds(estimate, low, high) do
    {valid_low, valid_high} = estimate.valid_device_us

    if le?(q(valid_low), low) and le?(high, q(valid_high)) do
      {observed_low, observed_high} = estimate.probe_span_us
      distance = maxq(q(0), maxq(sub(q(observed_low), low), sub(high, q(observed_high))))
      error = mul(distance, estimate.holdover_rate)
      earliest = estimate.vertices |> Enum.map(&value(&1, low)) |> Enum.reduce(&minq/2)
      latest = estimate.vertices |> Enum.map(&value(&1, high)) |> Enum.reduce(&maxq/2)
      {:ok, {floorq(sub(earliest, error)), ceilq(add(latest, error))}}
    else
      {:unavailable, :outside_validity}
    end
  end

  defp clip([], _plane), do: []

  defp clip([first | rest] = polygon, plane) do
    Enum.zip(polygon, rest ++ [first])
    |> Enum.flat_map(fn {p, next} ->
      fp = residual(p, plane)
      fnx = residual(next, plane)

      case {le?(fp, q(0)), le?(fnx, q(0))} do
        {true, true} -> [next]
        {true, false} -> [intersection(p, next, fp, fnx)]
        {false, true} -> [intersection(p, next, fp, fnx), next]
        {false, false} -> []
      end
    end)
    |> Enum.uniq()
  end

  defp residual({a, b}, {x, y, limit}), do: sub(add(mul(x, a), mul(y, b)), limit)

  defp intersection({a, b}, {c, d}, fp, fnx) do
    t = divide(fp, sub(fp, fnx))
    {add(a, mul(t, sub(c, a))), add(b, mul(t, sub(d, b)))}
  end

  defp bounded_probes([], _), do: :ok
  defp bounded_probes([_ | _], 0), do: {:unavailable, :probe_limit}
  defp bounded_probes([_ | tail], count), do: bounded_probes(tail, count - 1)
  defp bounded_probes(_, _), do: {:unavailable, :invalid_probe}

  defp check_policy(policy) do
    if valid_policy?(policy), do: :ok, else: {:unavailable, :invalid_policy}
  end

  defp valid_policy?(
         %{
           generation: generation,
           a_min: amin,
           a_max: amax,
           epsilon_us: eps,
           host_now_us: now,
           max_probe_age_us: age,
           valid_device_us: {low, high},
           holdover_rate: wander
         } = policy
       )
       when map_size(policy) == 8 do
    generation?(generation) and valid_host_time?(now, age) and
      valid_device_range?(low, high) and
      Enum.all?([amin, amax, eps, wander], &rational?/1) and
      positive?(amin) and le?(q(amin), q(amax)) and nonnegative?(eps) and nonnegative?(wander)
  end

  defp valid_policy?(_policy), do: false

  defp valid_host_time?(now, age), do: signed?(now) and unsigned?(age)

  defp valid_device_range?(low, high), do: signed?(low) and signed?(high) and low <= high

  defp check_probes(probes, policy) do
    {low, high} = policy.valid_device_us

    cond do
      not Enum.all?(probes, &valid_probe?/1) ->
        {:unavailable, :invalid_probe}

      Enum.any?(probes, &(&1.generation != policy.generation)) ->
        {:unavailable, :generation_mismatch}

      Enum.any?(probes, fn probe ->
        probe.h4 > policy.host_now_us or
            policy.host_now_us - probe.h4 > policy.max_probe_age_us
      end) ->
        {:unavailable, :stale_probe}

      Enum.any?(probes, &(&1.d2 < low or &1.d3 > high)) ->
        {:unavailable, :probe_outside_validity}

      true ->
        :ok
    end
  end

  defp valid_probe?(%{generation: generation, h1: h1, d2: d2, d3: d3, h4: h4} = probe)
       when map_size(probe) == 5 do
    generation?(generation) and Enum.all?([h1, d2, d3, h4], &signed?/1) and h1 <= h4 and d2 <= d3
  end

  defp valid_probe?(_probe), do: false

  defp valid_anchor?(
         %{
           sample_index: origin,
           device_us: time,
           period_min_us: low,
           period_max_us: high,
           error_us: error,
           generation: generation
         } = anchor,
         index
       )
       when map_size(anchor) == 6 do
    generation?(generation) and unsigned?(origin) and unsigned?(index) and
      Enum.all?([time, low, high, error], &rational?/1) and
      positive?(low) and le?(q(low), q(high)) and nonnegative?(error)
  end

  defp valid_anchor?(_anchor, _index), do: false
  defp rational?(value) when is_integer(value), do: signed?(value)
  defp rational?({n, d}), do: signed?(n) and unsigned?(d) and d > 0
  defp rational?(_value), do: false
  defp positive?(value), do: not le?(q(value), q(0))
  defp nonnegative?(value), do: le?(q(0), q(value))
  defp q(n) when is_integer(n), do: {bounded(n), 1}
  defp q({n, d}) when d < 0, do: q({-n, -d})

  defp q({n, d}) do
    bounded(n)
    bounded(d)
    gcd = Integer.gcd(abs(n), d)
    {div(n, gcd), div(d, gcd)}
  end

  defp add({a, b}, {c, d}), do: q({bounded(product(a, d) + product(c, b)), product(b, d)})
  defp sub({a, b}, {c, d}), do: q({bounded(product(a, d) - product(c, b)), product(b, d)})
  defp mul({a, b}, {c, d}), do: q({product(a, c), product(b, d)})
  defp divide({a, b}, {c, d}), do: q({product(a, d), product(b, c)})
  defp le?({a, b}, {c, d}), do: product(a, d) <= product(c, b)
  defp minq(a, b), do: if(le?(a, b), do: a, else: b)
  defp maxq(a, b), do: if(le?(a, b), do: b, else: a)
  defp value({a, b}, device_time), do: add(mul(a, device_time), b)
  defp floorq({n, d}), do: Integer.floor_div(n, d)
  defp ceilq({n, d}), do: -Integer.floor_div(-n, d)
  defp unsigned?(n), do: is_integer(n) and n >= 0 and n <= @max_input
  defp signed?(n), do: is_integer(n) and abs(n) <= @max_input
  defp generation?({a, b}), do: generation_atom?(a) and generation_atom?(b)
  defp generation?(value), do: generation_atom?(value)
  defp generation_atom?(value), do: unsigned?(value) or MedEx.ContractRules.id?(value)
  defp bounded(n) when is_integer(n) and abs(n) <= @max_arithmetic, do: n
  defp bounded(_), do: throw(:arithmetic_limit)
  defp product(a, b), do: bounded(a * b)

  defp guarded(operation) do
    operation.()
  catch
    :arithmetic_limit -> {:unavailable, :arithmetic_limit}
  end
end
