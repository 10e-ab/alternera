defmodule Alternera.Testing.Simulator.Results do
  @moduledoc """
  A run's result as it grows: the counts of every node (`Simulator.Counts`)
  added up for each send row, each answer rule, each call and over time.

  A call is counted once, under the send row it belongs to, whether it is the
  row's own request or one that request led to, and what answered it. The
  sums by rule and by call are made from those, so the parts always agree.

  `totals/2` and `series/1` give it as plain values, the shape
  `Testing.SimulationRun` stores and a page draws.
  """

  alias Alternera.Testing.Simulator.Counts

  @points 300
  @window_s 10
  @min_requests 20
  # A problem's text may hold a value of its request, so a row keeps this many
  # different ones and adds the rest up.
  @max_problems 20
  @max_problem_chars 300
  @other_problems "Other problems"
  # A script names the values it passes on, so a run lists this many names.
  @max_links 50
  @other_links "Other names"

  defstruct planned: %{},
            sent: %{},
            calls: %{},
            hosts: %{},
            recorder: %{},
            links: %{},
            loader: %{},
            points: %{},
            recent: %{},
            width: 1

  @type t :: %__MODULE__{}

  @doc "An empty result of a run with `plan`."
  @spec new(map()) :: t()
  def new(plan) do
    %__MODULE__{
      planned: Map.new(plan.rows, &{&1.id, ceil(&1.per_second * plan.duration_s)}),
      sent: Map.new(plan.rows, &{&1.id, %{}}),
      width: max(ceil(plan.duration_s / @points), 1)
    }
  end

  @doc "Adds what a node counted."
  @spec add(t(), [{Counts.key(), non_neg_integer()}]) :: t()
  def add(results, counts), do: Enum.reduce(counts, results, &add_one/2)

  defp add_one({{_second, :sent, row, {tag, text}}, amount}, results)
       when tag in [:problem, :after_problem] do
    bounded = {tag, problem(Map.get(results.sent, row, %{}), tag, text)}
    bump(results, :sent, row, bounded, amount)
  end

  defp add_one({{_second, :link, name, field}, amount}, results) do
    name =
      if is_map_key(results.links, name) or map_size(results.links) < @max_links,
        do: name,
        else: @other_links

    bump(results, :links, name, field, amount)
  end

  # What a row was to send of the recorded window, known as it is read.
  defp add_one({{_second, :sent, row, :planned}, amount}, results) do
    %{
      results
      | planned: Map.update(results.planned, row, amount, &(&1 + amount)),
        sent: Map.put_new(results.sent, row, %{})
    }
  end

  defp add_one({{_second, :loader, _key, field}, amount}, results),
    do: %{results | loader: Map.update(results.loader, field, amount, &(&1 + amount))}

  defp add_one({{second, :sent, row, field}, amount}, results) do
    results
    |> bump(:sent, row, field, amount)
    |> point(second, sent_point(field), amount)
    |> recent(second, field, amount)
  end

  defp add_one({{second, :call, key, field}, amount}, results) do
    results |> bump(:calls, key, field, amount) |> point(second, call_point(field), amount)
  end

  defp add_one({{second, :host, host, field}, amount}, results) do
    results |> bump(:hosts, host, field, amount) |> point(second, host_point(field), amount)
  end

  defp add_one({{second, :recorder, buffer, field}, amount}, results) do
    results
    |> bump(:recorder, buffer, field, amount)
    |> point(second, recorder_point(field), amount)
  end

  defp problem(counts, tag, text) do
    text = String.slice(text, 0, @max_problem_chars)

    if is_map_key(counts, {tag, text}) or problems(counts, tag) < @max_problems,
      do: text,
      else: @other_problems
  end

  defp problems(counts, tag), do: Enum.count(counts, &match?({{^tag, _text}, _amount}, &1))

  defp sent_point(field) when field in [:sent, :not_sent], do: field
  # A failure in the second its request left, not the one it was known in
  # (`:failed`), which the stop rule counts by.
  defp sent_point(:failed_of), do: :failed
  defp sent_point({:late, _bucket} = late), do: late
  defp sent_point({:us, _bucket} = us), do: us
  defp sent_point(_field), do: nil

  defp call_point(:calls), do: :calls
  defp call_point(_field), do: nil
  defp host_point(:held_ms), do: :held_ms
  defp host_point(_field), do: nil
  defp recorder_point(:held_ms), do: :recorder_held_ms
  defp recorder_point(_field), do: nil

  defp bump(results, part, key, field, amount) do
    Map.update!(results, part, fn rows ->
      Map.update(
        rows,
        key,
        %{field => amount},
        &Map.update(&1, field, amount, fn n -> n + amount end)
      )
    end)
  end

  defp point(results, _second, nil, _amount), do: results

  defp point(results, second, field, amount),
    do: bump(results, :points, div(second, results.width), field, amount)

  defp recent(results, second, field, amount) when field in [:failed, :answered] do
    recent =
      results.recent
      |> Map.update(
        second,
        %{field => amount},
        &Map.update(&1, field, amount, fn n -> n + amount end)
      )

    %{results | recent: still_recent(recent, second)}
  end

  defp recent(results, _second, _field, _amount), do: results

  # What `failing/2` may still read: twenty seconds, or as far back as the
  # last requests it needs.
  defp still_recent(recent, second) do
    recent
    |> Enum.sort(:desc)
    |> Enum.reduce({%{}, 0}, fn {at, counts}, {kept, settled} ->
      if at >= second - 2 * @window_s or settled < @min_requests,
        do: {Map.put(kept, at, counts), settled + settled(counts)},
        else: {kept, settled}
    end)
    |> elem(0)
  end

  defp settled(counts), do: Map.get(counts, :failed, 0) + Map.get(counts, :answered, 0)

  @doc """
  The percentage that failed of the requests settled in the ten seconds up to
  `second`, or of the last #{@min_requests} when those seconds hold fewer,
  with which of the two it is. Nil until #{@min_requests} have settled: a few
  failures say nothing yet.
  """
  @spec failing(t(), non_neg_integer()) :: {float(), :seconds | :requests} | nil
  def failing(results, second) do
    {window, before} =
      results.recent |> Enum.sort(:desc) |> Enum.split_while(&(elem(&1, 0) > second - @window_s))

    window = Enum.map(window, &elem(&1, 1))
    enough = fn counts -> counts |> Enum.map(&settled/1) |> Enum.sum() >= @min_requests end

    if enough.(window) do
      {failed_percent(window), :seconds}
    else
      # Whole seconds, so it may be a few more than the last twenty.
      window =
        Enum.reduce_while(before, window, fn {_at, counts}, window ->
          if enough.(window), do: {:halt, window}, else: {:cont, [counts | window]}
        end)

      if enough.(window), do: {failed_percent(window), :requests}
    end
  end

  defp failed_percent(window),
    do: sum(window, :failed) * 100 / (window |> Enum.map(&settled/1) |> Enum.sum())

  defp sum(rows, field), do: rows |> Enum.map(&Map.get(&1, field, 0)) |> Enum.sum()

  @doc "The counts and times of each part, `elapsed_s` into the run."
  @spec totals(t(), non_neg_integer()) :: map()
  def totals(results, elapsed_s) do
    sent = Map.values(results.sent)
    led_to = Enum.group_by(results.calls, fn {{row, sent?, _, _, _}, _} -> {row, sent?} end)

    %{
      "elapsed_s" => elapsed_s,
      "planned" => results.planned |> Map.values() |> Enum.sum(),
      "sent" => sum(sent, :sent),
      "failed" => sum(sent, :failed),
      "not_sent" => sum(sent, :not_sent),
      # Of those that failed, the ones that never left.
      "failed_unsent" => sum(sent, :failed_unsent),
      # Answers the After section of the request's pipeline failed on.
      "after_failed" => sum(sent, :after_failed),
      # Requests left out because the one they depend on failed
      # (`Simulator.Links`).
      "skipped" => sum(sent, :skipped),
      # Of the recorded window: requests that cannot be sent as they are,
      # requests the loader handed over after they were due, and whether the
      # run ended before the window was read to its end.
      "left_out" => sum(sent, :left_out),
      "loaded_late" => Map.get(results.loader, :requests, 0),
      "window_unread" => Map.get(results.loader, :unread, 0) > 0,
      "rows" =>
        for {id, counts} <- results.sent do
          counts
          |> times()
          |> Map.merge(%{
            "id" => id,
            "planned" => results.planned[id],
            "sent" => Map.get(counts, :sent, 0),
            "failed" => Map.get(counts, :failed, 0),
            "not_sent" => Map.get(counts, :not_sent, 0),
            "skipped" => Map.get(counts, :skipped, 0),
            "after_failed" => Map.get(counts, :after_failed, 0),
            "left_out" => Map.get(counts, :left_out, 0),
            # How long the row's requests took when they were recorded.
            "recorded_p50_ms" => percentile(counts, :recorded_us, 0.5),
            "recorded_p95_ms" => percentile(counts, :recorded_us, 0.95),
            "statuses" => tagged(counts, :status),
            "problems" => tagged(counts, :problem),
            "after_problems" => tagged(counts, :after_problem),
            "late_p95_ms" => percentile(counts, :late, 0.95),
            # Where the row's own requests went, and what they led to.
            "sent_to" => calls(Map.get(led_to, {id, true}, [])),
            "led_to" => calls(Map.get(led_to, {id, false}, []))
          })
        end,
      "answers" =>
        for {answered_by, counts} <- added_up(results.calls, &elem(&1, 2)) do
          Map.put(call(counts), "answered_by", answered_by)
        end,
      "calls" => calls(results.calls),
      "links" => links(results.links),
      # By the rule that let the calls through, and the host.
      "held_hosts" =>
        for {{answered_by, host}, counts} <- results.hosts do
          host |> held(counts) |> Map.put("answered_by", answered_by)
        end,
      "held_by_recorder" => for({buffer, counts} <- results.recorder, do: held(buffer, counts))
    }
  end

  @doc "The counts over time, each point `second` into the run and as many seconds long as the first two are apart."
  @spec series(t()) :: [map()]
  def series(results) do
    for {index, counts} <- Enum.sort(results.points) do
      %{
        "second" => index * results.width,
        "seconds" => results.width,
        "sent" => Map.get(counts, :sent, 0),
        "failed" => Map.get(counts, :failed, 0),
        "not_sent" => Map.get(counts, :not_sent, 0),
        "calls" => Map.get(counts, :calls, 0),
        "p95_ms" => percentile(counts, :us, 0.95),
        "late_p95_ms" => percentile(counts, :late, 0.95),
        "held_ms" => Map.get(counts, :held_ms, 0),
        "recorder_held_ms" => Map.get(counts, :recorder_held_ms, 0)
      }
    end
  end

  # The values requests passed on to later ones, by the name a script gave
  # them (`Simulator.Links`).
  defp links(counted) do
    for {name, counts} <- Enum.sort(counted) do
      %{
        "name" => name,
        "remembered" => Map.get(counts, :remembered, 0),
        # The answer held no value to remember.
        "made_none" => Map.get(counts, :made_none, 0),
        "recalled" => Map.get(counts, :recalled, 0),
        # No request made it, so the script went on with what it gave itself.
        "fallback" => Map.get(counts, :fallback, 0),
        "skipped" => Map.get(counts, :skipped, 0),
        "waited" => Map.get(counts, :waited, 0),
        "longest_wait_ms" => percentile(counts, :us, 1.0)
      }
    end
  end

  # The calls with the same answer, method and host as one.
  defp calls(counted) do
    for {{answered_by, method, host}, counts} <-
          added_up(counted, fn {_row, _sent?, rule, method, host} -> {rule, method, host} end) do
      Map.merge(call(counts), %{
        "answered_by" => answered_by,
        "method" => method,
        "host" => host
      })
    end
  end

  defp call(counts) do
    counts
    |> times()
    |> Map.merge(%{
      "calls" => Map.get(counts, :calls, 0),
      "failed" => Map.get(counts, :failed, 0),
      # Answered from the recording, the recording had no answer, and
      # answered by its place among calls that may have come in another order.
      "recorded" => Map.get(counts, :recorded, 0),
      "missed" => Map.get(counts, :missed, 0),
      "maybe_mismatched" => Map.get(counts, :maybe_mismatched, 0),
      "recorded_p50_ms" => percentile(counts, :recorded_us, 0.5),
      "recorded_p95_ms" => percentile(counts, :recorded_us, 0.95),
      "statuses" => tagged(counts, :status),
      "refused" => tagged(counts, :refused)
    })
  end

  defp added_up(counted, key) do
    counted
    |> Enum.reduce(%{}, fn {call, counts}, sums ->
      Map.update(sums, key.(call), counts, &Map.merge(&1, counts, fn _field, a, b -> a + b end))
    end)
    |> Enum.sort()
  end

  defp held(name, counts) do
    %{
      "name" => to_string(name),
      "held" => Map.get(counts, :held, 0),
      "held_ms" => Map.get(counts, :held_ms, 0)
    }
  end

  defp times(counts),
    do: %{"p50_ms" => percentile(counts, :us, 0.5), "p95_ms" => percentile(counts, :us, 0.95)}

  defp percentile(counts, tag, share) do
    buckets = for {{^tag, bucket}, amount} <- counts, into: %{}, do: {bucket, amount}
    ms = Counts.percentile(buckets, share)
    ms && Float.round(ms, 1)
  end

  defp tagged(counts, tag),
    do: for({{^tag, value}, amount} <- counts, into: %{}, do: {to_string(value), amount})
end
