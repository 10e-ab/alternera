defmodule AlterneraWeb.SimulationRunLive.Result do
  @moduledoc """
  A run's stored result (`Testing.SimulationRun`: its `setup`, `totals` and
  `series`) as the rows and words its page shows.

  The setup says what there is, in its own order, and the totals are looked up
  by id, so a send row that sent nothing has its row too. A run stored before
  the totals held a row's calls (`sent_to`, `led_to`) or the sums by rule
  (`answers`) shows none.

  A run that played a recorded window has it in its setup (`"window"`). Its
  rows of recorded requests, and the requests no row matched (`"rest"`), are
  planned as the window is read, and its times stand beside the recorded
  ones.
  """

  import AlterneraWeb.Tests.SimulationParts,
    only: [counted: 2, duration: 1, ms: 1, number: 1, plain: 1, rate: 1]

  alias Alternera.HostPattern
  alias Alternera.Testing.Simulation.Rows
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.UrlHelpers
  alias Plug.Conn.Status

  # Requests that leave later than this are behind: well above what a busy
  # node's scheduling costs, well below what changes the load a second. A row
  # that sends seldom may be later, by a quarter of the time between two of
  # its requests: its first one, which finds nothing warm, is among the few.
  @behind_ms 100
  @most_behind_ms 1_000

  # What the sender says of requests whose time ran out before they left.
  @behind "Behind."

  # The rate now is that of the last ten seconds, or of as long as ten
  # requests take in a slower run.
  @rate_window_s 10
  @rate_window_requests 10

  @shown_failures 3

  # -- the figures -----------------------------------------------------------

  @doc "How long the run sends, in seconds."
  @spec duration_s(map()) :: pos_integer()
  def duration_s(run), do: run.setup["duration_seconds"]

  @doc "How far into its sending the run is, or ended, in seconds."
  @spec elapsed_s(map()) :: non_neg_integer()
  def elapsed_s(run), do: min(run.totals["elapsed_s"] || 0, duration_s(run))

  @doc "The recorded window the run played, as its setup says it, or nil."
  @spec window(map()) :: map() | nil
  def window(run), do: run.setup["window"]

  @doc """
  The requests a second the setup asks for. Of a recorded window it is what
  was read of it so far, over the time that took: the window has no rate of
  its own.
  """
  @spec planned_per_second(map()) :: float()
  def planned_per_second(run) do
    steady = run.setup |> list("sent") |> Enum.map(&Rows.per_second/1) |> Enum.sum()
    steady + from_window_per_second(run)
  end

  defp from_window_per_second(run) do
    over = if run.status == :finished, do: duration_s(run), else: elapsed_s(run)

    if window(run) && over > 0 do
      ids = ["rest" | for(row <- list(run.setup, "sent"), Rows.recorded?(row), do: row["id"])]

      planned =
        for row <- list(run.totals, "rows"), row["id"] in ids, do: row["planned"] || 0

      Enum.sum(planned) / over
    else
      0.0
    end
  end

  @doc "Which pass of its window the run is in, and how fast it plays it; nil without a window."
  @spec playback(map()) :: String.t() | nil
  def playback(run) do
    with %{} = window <- window(run) do
      repeat = max(window["repeat"] || 1, 1)
      pass_s = max(duration_s(run) / repeat, 1)
      pass = min(trunc(elapsed_s(run) / pass_s) + 1, repeat)

      speed =
        case window["playback_speed"] || 1 do
          speed when speed == 1 -> "Playback as recorded"
          speed -> "Playback ×#{plain(speed)}"
        end

      "Pass #{pass} of #{repeat}. #{speed}"
    end
  end

  @doc "How the window was read: whether the run ended before its end, and what came late."
  @spec loader(map()) :: %{unread?: boolean(), late: String.t() | nil}
  def loader(run) do
    %{
      unread?: run.totals["window_unread"] == true,
      late:
        case run.totals["loaded_late"] || 0 do
          0 -> nil
          1 -> "1 request was handed over late by the loader"
          n -> "#{number(n)} requests were handed over late by the loader"
        end
    }
  end

  @doc "How many seconds each point of the run's series covers."
  @spec point_s(map()) :: pos_integer()
  def point_s(%{series: [%{"seconds" => seconds} | _rest]}), do: seconds
  def point_s(_run), do: 1

  @doc """
  The nodes the run's requests left from, one row each, or `[]` when the
  proxy node sent them itself (or the run is older than load nodes).

  A row's `state` is `:sending`, `:done` or `{:lost, second}`: the second of
  the run a load node was lost at, where its share stopped.
  """
  @spec sent_from(map()) :: [map()]
  def sent_from(run) do
    nodes =
      for %{"node" => node} = entry when is_binary(node) <- sent_from_entries(run), do: entry

    if Enum.any?(nodes, &(&1["load_node"] == true)) do
      for {entry, index} <- Enum.with_index(nodes) do
        %{
          dom_id: "simulation-run-sent-from-#{index}",
          node: entry["node"],
          load_node?: entry["load_node"] == true,
          sent: if(is_integer(entry["sent"]), do: entry["sent"], else: 0),
          state: sent_from_state(entry["lost_at_s"], run.status)
        }
      end
    else
      []
    end
  end

  defp sent_from_entries(%{totals: %{"sent_from" => entries}}) when is_list(entries), do: entries
  defp sent_from_entries(_run), do: []

  defp sent_from_state(second, _status) when is_integer(second), do: {:lost, second}
  defp sent_from_state(_not_lost, :running), do: :sending
  defp sent_from_state(_not_lost, _over), do: :done

  @doc "The four figures at the top; `ends` says when it ends or ended."
  @spec tiles(map(), String.t()) :: [map()]
  def tiles(run, ends) do
    running? = run.status == :running
    sent = run.totals["sent"] || 0

    [
      %{id: "time", label: "Time", value: time(run), detail: ends},
      %{
        id: "sent",
        label: if(running?, do: "Sent so far", else: "Sent"),
        value: "#{number(sent)} of #{number(planned(run))}",
        detail: sent_detail(run.totals)
      },
      %{
        id: "rate",
        label: if(running?, do: "Rate now", else: "Average rate"),
        value: rate_words(if(running?, do: rate_now(run), else: average_rate(run))),
        detail:
          if(window(run),
            do: "The recording gave #{rate_words(planned_per_second(run))}",
            else: "Planned #{rate_words(planned_per_second(run))}"
          )
      },
      Map.merge(%{id: "pace", label: "Pace"}, pace(run))
    ]
  end

  defp time(run) do
    total = duration_s(run)
    elapsed = elapsed_s(run)
    # While it goes, whole minutes are enough.
    elapsed =
      if run.status == :running and elapsed >= 60, do: elapsed - rem(elapsed, 60), else: elapsed

    cond do
      total < 60 ->
        "#{elapsed} of #{duration(total)}"

      total < 3600 and elapsed >= 60 and rem(elapsed, 60) == 0 and rem(total, 60) == 0 ->
        "#{div(elapsed, 60)} of #{duration(total)}"

      true ->
        "#{duration(elapsed)} of #{duration(total)}"
    end
  end

  defp planned(run),
    do:
      run.totals["planned"] ||
        run.setup |> list("sent") |> Enum.map(&planned(&1, run)) |> Enum.sum()

  defp planned(setup_row, run), do: ceil(Rows.per_second(setup_row) * duration_s(run))

  defp failed_words(0, 0), do: "None failed"
  defp failed_words(0, _unsent), do: nil
  defp failed_words(failed, _unsent), do: "#{number(failed)} failed"

  defp sent_detail(totals) do
    unsent = totals["failed_unsent"] || 0
    failed = (totals["failed"] || 0) - unsent
    not_sent = (totals["not_sent"] || 0) - unsent
    skipped = totals["skipped"] || 0
    after_failed = totals["after_failed"] || 0

    [
      failed_words(failed, unsent),
      unsent > 0 && "#{number(unsent)} could not be sent",
      not_sent > 0 && "#{number(not_sent)} not sent",
      skipped > 0 && "#{number(skipped)} skipped",
      after_failed > 0 && "After failed on #{counted(after_failed, "answer")}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  @doc """
  The requests a second over the last points whose time is over. Nil before the
  first, and while a slow run is too young to have a rate: two requests in its
  first seconds are not twice what is planned.
  """
  @spec rate_now(map()) :: float() | nil
  def rate_now(run) do
    point = point_s(run)
    until = elapsed_s(run) |> div(point) |> Kernel.*(point)
    planned = planned_per_second(run)
    slow = if planned > 0, do: ceil(@rate_window_requests / planned), else: 0
    window = ceil(max(@rate_window_s, slow) / point) * point
    from = max(until - window, 0)

    young? = until < @rate_window_s and planned * until < @rate_window_requests

    if until > 0 and not young? do
      sent = for %{"second" => at, "sent" => n} <- run.series, at >= from, at < until, do: n
      Enum.sum(sent) / (until - from)
    end
  end

  defp average_rate(run) do
    if elapsed_s(run) > 0, do: (run.totals["sent"] || 0) / elapsed_s(run)
  end

  defp rate_words(nil), do: "–"
  defp rate_words(per_second) when per_second == 0, do: "0 a second"
  defp rate_words(per_second), do: rate(per_second)

  @doc "Whether the requests leave at their planned times, by the row that is latest."
  @spec pace(map()) :: %{value: String.t(), detail: String.t()}
  def pace(run) do
    rows = list(run.totals, "rows")
    planned = run.setup |> list("sent") |> Map.new(&{&1["id"], &1})
    late_rows = Enum.reject(rows, &is_nil(&1["late_p95_ms"]))
    late = late_rows |> Enum.map(& &1["late_p95_ms"]) |> Enum.max(fn -> nil end)
    behind? = Enum.any?(late_rows, &(&1["late_p95_ms"] > may_be_late_ms(planned[&1["id"]])))

    left_out = rows |> Enum.map(&behind/1) |> Enum.sum()

    %{
      value:
        cond do
          left_out > 0 or behind? -> "Behind"
          late == nil -> "–"
          true -> "On time"
        end,
      detail:
        [
          if(late,
            do: "95 of 100 left within #{ms(late)} of their time",
            else: "Nothing has left"
          ),
          left_out > 0 && "#{number(left_out)} never left",
          loader(run).late
        ]
        |> Enum.filter(& &1)
        |> Enum.join(", ")
    }
  end

  # A recorded row has no rate of its own.
  defp may_be_late_ms(nil), do: @behind_ms

  defp may_be_late_ms(setup_row) do
    per_second = if Rows.recorded?(setup_row), do: 0, else: Rows.per_second(setup_row)

    if per_second > 0,
      do: (250 / per_second) |> max(@behind_ms) |> min(@most_behind_ms),
      else: @behind_ms
  end

  defp behind(row), do: map(row, "problems")[@behind] || 0

  # -- why it ended ----------------------------------------------------------

  @doc "What to say of a run that ended by itself or was interrupted: `{title, text}`, or nil."
  @spec ending(map()) :: {String.t(), String.t()} | nil
  def ending(%{status: :failing} = run),
    do: {"Stopped by itself: #{reason(run)}", most_failures(run) || "No request had failed."}

  def ending(%{status: :interrupted} = run),
    do: {"Interrupted: #{reason(run)}", "The figures are what was counted until then."}

  # A person's Stop is said by the pill.
  def ending(%{status: :stopped, stop_reason: "Stopped by " <> _name}), do: nil

  def ending(%{status: :stopped, stop_reason: reason} = run) when is_binary(reason),
    do: {"Stopped: #{reason(run)}", "The figures are what was counted until then."}

  def ending(_run), do: nil

  defp reason(%{stop_reason: "The " <> rest}), do: "the " <> String.trim_trailing(rest, ".")

  defp reason(%{stop_reason: reason}) when is_binary(reason),
    do: String.trim_trailing(reason, ".")

  defp reason(_run), do: "no reason was written"

  defp most_failures(run) do
    run.totals
    |> list("rows")
    |> Enum.flat_map(&sent_failures/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {kind, amounts} -> {kind, Enum.sum(amounts)} end)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
    |> case do
      nil -> nil
      failure -> "The most common failure: #{failure_words(failure)}."
    end
  end

  @doc "How long the recorder held connections back, and when: a sentence, or nil when it did not."
  @spec recorder(map()) :: String.t() | nil
  def recorder(run) do
    case run.totals
         |> list("held_by_recorder")
         |> Enum.map(&(&1["held_ms"] || 0))
         |> Enum.sum() do
      0 -> nil
      ms -> "The recorder held connections back for #{seconds(ms)}#{held_when(run)}"
    end
  end

  defp held_when(run) do
    minutes =
      for %{"recorder_held_ms" => ms, "second" => at, "seconds" => seconds} when ms > 0 <-
            run.series,
          second <- [at, at + seconds - 1],
          do: div(second, 60) + 1

    case Enum.min_max(minutes, fn -> nil end) do
      nil -> ""
      {minute, minute} -> " in minute #{minute}"
      {first, last} -> " between minutes #{first} and #{last}"
    end
  end

  defp seconds(ms) when ms < 100, do: "#{ms} ms"
  defp seconds(ms) when ms < 120_000, do: seconds_words(ms / 1000)
  defp seconds(ms), do: duration(round(ms / 1000))

  defp seconds_words(seconds) do
    case plain(Float.round(seconds, 1)) do
      "1" -> "1 second"
      words -> "#{words} seconds"
    end
  end

  # -- what was sent ---------------------------------------------------------

  @doc """
  A row for each send row of the setup, in its order.
  """
  @spec sent(map()) :: [map()]
  def sent(run) do
    totals = run.totals |> list("rows") |> Map.new(&{&1["id"], &1})
    kinds = kinds(run)

    rows = list(run.setup, "sent") ++ rest_sent(run, totals)

    for {setup_row, index} <- Enum.with_index(rows) do
      row = Map.get(totals, setup_row["id"], %{})
      targets = row |> list("sent_to") |> busiest_first()

      %{
        id: setup_row["id"],
        dom_id: "sent-#{index}",
        name: sent_name(setup_row),
        target: target(targets, setup_row["method"]),
        narrow: narrow(targets),
        opens: targets |> narrow() |> opens(),
        notes: sent_notes(setup_row, row),
        planned: row["planned"] || planned(setup_row, run),
        sent: row["sent"] || 0,
        failed: row["failed"] || 0,
        after_failed: row["after_failed"] || 0,
        prepared_by: prepared_by(setup_row),
        # The monitor's filters for its answers of 400 and up, where it had any.
        failing: if(bad_statuses(row) != [], do: Map.put(narrow(targets), "status", "4xx|5xx")),
        p50_ms: row["p50_ms"],
        p95_ms: row["p95_ms"],
        recorded_p50_ms: row["recorded_p50_ms"],
        recorded_p95_ms: row["recorded_p95_ms"],
        slower?: slower?(row),
        hosts: hosts(targets),
        led_to: row |> list("led_to") |> busiest_first() |> Enum.map(&call(&1, kinds))
      }
    end
  end

  # The recorded requests no send row matched: a row of the result alone.
  defp rest_sent(run, totals) do
    case window(run) do
      %{} = window ->
        volume = window["rest_volume"] || 0

        if volume > 0 or is_map_key(totals, "rest"),
          do: [%{"id" => "rest", "kind" => "recorded", "volume" => volume}],
          else: []

      nil ->
        []
    end
  end

  defp sent_name(%{"id" => "rest", "kind" => "recorded"}), do: "Everything else"

  defp sent_name(%{"kind" => "recorded"} = row) do
    {_id, title, conditions} = rule_title(row)
    "Recorded requests to #{title}#{if conditions, do: ", with conditions"}"
  end

  defp sent_name(row), do: row["name"] || "A saved request"

  # The private pipeline that changes the row's requests, or nil. Two rows may
  # send the same request, told apart by it.
  defp prepared_by(%{"pipeline_id" => id, "pipeline" => name})
       when is_binary(id) and is_binary(name),
       do: %{id: id, name: name}

  defp prepared_by(_setup_row), do: nil

  # Whether half of them, or the slowest of them, took longer than recorded.
  defp slower?(counts) do
    Enum.any?([{"p50_ms", "recorded_p50_ms"}, {"p95_ms", "recorded_p95_ms"}], fn {now, then} ->
      is_number(counts[now]) and is_number(counts[then]) and counts[now] > counts[then]
    end)
  end

  defp busiest_first(calls), do: Enum.sort_by(calls, & &1["calls"], :desc)

  defp target([], method), do: method || ""
  defp target([call], _method), do: call_target(call)

  defp target([call | others], _method),
    do: "#{call_target(call)} and #{counted(length(others), "other")}"

  # The host may be left out: a run's result lists so many calls apart, and
  # adds the rest up under neither method nor host.
  defp call_target(%{"method" => method, "host" => host}) do
    case String.trim("#{method} #{host}") do
      "" -> "Other calls"
      target -> target
    end
  end

  defp hosts(calls), do: for(%{"host" => host} when host not in [nil, ""] <- calls, do: host)

  # The monitor's filters for a row's own requests, where they all went to one
  # host or with one method.
  defp narrow(calls) do
    for {filter, field} <- [{"methods", "method"}, {"url", "host"}],
        [only] when only not in [nil, ""] <- [calls |> Enum.map(& &1[field]) |> Enum.uniq()],
        into: %{},
        do: {filter, only}
  end

  # What the monitor then shows. Nothing recorded tells one row's requests
  # from another's with the same method and host.
  defp opens(narrow) do
    requests =
      ["this run’s", narrow["methods"], "requests"] |> Enum.filter(& &1) |> Enum.join(" ")

    to = if host = narrow["url"], do: " to #{host}", else: ""
    "Show #{requests}#{to} in the monitor"
  end

  defp call(call, kinds) do
    %{
      target: call_target(call),
      by: Map.get(kinds, call["answered_by"], "Another rule"),
      calls: call["calls"] || 0,
      failed: call["failed"] || 0,
      p50_ms: call["p50_ms"],
      p95_ms: call["p95_ms"],
      recorded_p50_ms: call["recorded_p50_ms"],
      recorded_p95_ms: call["recorded_p95_ms"],
      slower?: slower?(call),
      notes: call |> call_failures() |> words(),
      hosts: hosts([call])
    }
  end

  defp sent_notes(%{"volume" => volume}, _row) when volume == 0, do: ["Volume ×0, not sent"]

  defp sent_notes(_setup_row, row) do
    left_out =
      case row["left_out"] || 0 do
        0 -> []
        n -> ["#{number(n)} left out: they cannot be sent as they are"]
      end

    # Left out on purpose, so neither a failure nor behind.
    skipped =
      case row["skipped"] || 0 do
        0 -> []
        n -> ["#{number(n)} skipped: the request they depend on failed"]
      end

    behind =
      case behind(row) do
        0 -> []
        n -> ["#{number(n)} not sent: the run was behind"]
      end

    words(sent_failures(row)) ++ after_words(row) ++ behind ++ skipped ++ left_out
  end

  # The request was answered, so it is not among the failed.
  defp after_words(row) do
    for {text, n} <- row |> map("after_problems") |> Enum.sort_by(&elem(&1, 1), :desc) do
      what = text |> String.replace_prefix("On the answer: ", "") |> String.trim_trailing(".")
      "The After section failed on #{counted(n, "answer")}: #{what}"
    end
  end

  # -- values passed between requests -----------------------------------------

  @doc """
  A row for each name a script gave a value it passed on (`Simulator.Links`),
  or `[]` when the run passed none.
  """
  @spec links(map()) :: [map()]
  def links(run) do
    for {link, index} <- run.totals |> list("links") |> Enum.with_index() do
      %{
        dom_id: "link-#{index}",
        name: link["name"],
        remembered: link["remembered"] || 0,
        recalled: link["recalled"] || 0,
        fallback: link["fallback"] || 0,
        skipped: link["skipped"] || 0,
        waited: link["waited"] || 0,
        notes: link_notes(link)
      }
    end
  end

  defp link_notes(link) do
    remembered = link["remembered"] || 0
    made_none = link["made_none"] || 0
    waited = link["waited"] || 0

    [
      (remembered == 0 and (link["fallback"] || 0) > 0) &&
        "Recalled but never remembered: check the name and the recorded value",
      made_none > 0 && "#{counted(made_none, "answer")} held no value to remember",
      waited > 0 && "Longest wait #{ms(link["longest_wait_ms"])}"
    ]
    |> Enum.filter(& &1)
  end

  # -- failures in words -----------------------------------------------------

  defp sent_failures(row) do
    problems = for {text, n} <- map(row, "problems"), text != @behind, do: {{:problem, text}, n}
    bad_statuses(row) ++ problems
  end

  defp call_failures(call) do
    refused = for {reason, n} <- map(call, "refused"), do: {{:refused, reason}, n}
    refused ++ bad_statuses(call)
  end

  defp bad_statuses(counts) do
    for {status, n} <- map(counts, "statuses"), String.to_integer(status) >= 400 do
      {{:status, status}, n}
    end
  end

  defp words(failures) do
    {shown, rest} = failures |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.split(@shown_failures)
    left = rest |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    Enum.map(shown, &failure_words/1) ++
      if(left > 0, do: ["#{number(left)} in other ways"], else: [])
  end

  defp failure_words({{:status, status}, n}), do: "#{number(n)} answered #{status_words(status)}"

  defp failure_words({{:problem, text}, n}),
    do: "#{number(n)} failed: #{String.trim_trailing(text, ".")}"

  defp failure_words({{:refused, reason}, n}), do: "#{number(n)} refused: #{refusal(reason)}"

  defp status_words(status) do
    "#{status} #{status |> String.to_integer() |> Status.reason_phrase()}"
  rescue
    # A code without a registered phrase says enough by itself.
    ArgumentError -> status
  end

  @doc "Why the proxy refused a call of a run (`Streaming.Termination`), in words."
  @spec refusal(String.t()) :: String.t()
  def refusal("simulation_host"), do: "the host is not allowed"
  def refusal("simulation_write"), do: "the rule lets nothing through that may change something"
  def refusal("simulation_rate"), do: "the highest rate was reached for too long"
  def refusal("simulation_over"), do: "the run was over"
  def refusal("simulation_login"), do: "the run’s login was used outside the run"
  def refusal("simulation_no_answer"), do: "nothing answers them"
  def refusal("simulation_no_recording"), do: "the recording has no answer for them"
  def refusal(reason), do: String.replace(reason, "_", " ")

  # -- what answered ---------------------------------------------------------

  # What `answered_by` stands for: a rule's id, or one of the hook's own words.
  defp kinds(run) do
    run.setup
    |> list("answers")
    |> Map.new(&{&1["id"], kind(&1["answer"])})
    |> Map.merge(%{
      "rest" => if(rest_recorded?(run), do: kind("recorded"), else: kind("mock")),
      "pipeline" => "A pipeline",
      "nothing" => "Nothing"
    })
  end

  defp kind("real"), do: "Real system"
  defp kind("recorded"), do: "Recorded answers"
  defp kind(_mock), do: "Mock"

  defp rest_recorded?(run), do: match?(%{"rest_answer" => "recorded"}, window(run))

  @doc """
  A row for each rule of the setup, in its order, then for what no rule
  answered, where there was any.
  """
  @spec answers(map()) :: [map()]
  def answers(run) do
    rules = list(run.setup, "answers")
    totals = run.totals |> list("answers") |> Map.new(&{&1["answered_by"], &1})
    kinds = kinds(run)
    held = run.totals |> list("held_hosts") |> Enum.group_by(& &1["answered_by"])
    by_id = Map.new(rules, &{&1["id"], &1})
    rest? = list(run.setup, "rest_mocks") != [] or rest_recorded?(run)
    factors = factors(run, rules)

    hosts =
      run.totals
      |> list("calls")
      |> Enum.group_by(& &1["answered_by"])
      |> Map.new(fn {id, calls} -> {id, hosts(calls)} end)

    others =
      for {id, title} <- [
            {"rest", "Everything else"},
            {"pipeline", "No rule"},
            {"nothing", "No rule"}
          ],
          is_map_key(totals, id) or (id == "rest" and rest?),
          do: {id, title, nil}

    for {{id, title, conditions}, index} <-
          Enum.with_index(Enum.map(rules, &rule_title/1) ++ others) do
      call = Map.get(totals, id, %{})

      %{
        dom_id: "answer-#{index}",
        rule: title,
        conditions: conditions,
        by: kinds[id],
        calls: call["calls"] || 0,
        failed: call["failed"] || 0,
        p50_ms: call["p50_ms"],
        p95_ms: call["p95_ms"],
        slower?: slower?(call),
        notes:
          recorded_notes(factors[id], call) ++
            held_notes(by_id[id], Map.get(held, id, [])) ++ words(call_failures(call)),
        hosts: [title | Map.get(hosts, id, [])]
      }
    end
  end

  # What the recorded time is multiplied by, for what the recording answers.
  defp factors(run, rules) do
    rest = if rest_recorded?(run), do: window(run)["rest_time_factor"] || 1

    rules
    |> Map.new(&{&1["id"], if(&1["answer"] == "recorded", do: &1["time_factor"] || 1)})
    |> Map.put("rest", rest)
  end

  # Of what the recording answered: how long an answer takes, and whether
  # every call found one.
  defp recorded_notes(nil, _call), do: []

  defp recorded_notes(factor, call) do
    calls = call["calls"] || 0
    missed = call["missed"] || 0
    mismatched = call["maybe_mismatched"] || 0

    [
      time_words(factor),
      cond do
        calls == 0 -> nil
        missed == 0 -> "Every call had a recorded answer"
        missed == 1 -> "1 call had no recorded answer"
        true -> "#{number(missed)} calls had no recorded answer"
      end,
      mismatched > 0 &&
        "#{number(mismatched)} answered by their position, which may differ from the recording"
    ]
    |> Enum.filter(& &1)
  end

  defp time_words(factor) when factor == 1, do: "As recorded"
  defp time_words(factor) when factor == 0, do: "Answers at once"
  defp time_words(factor), do: "×#{plain(factor)} the recorded time"

  defp rule_title(rule) do
    conditions = if rule["conditions"] not in [nil, [], %{}], do: "With conditions"
    title = if rule["host_pattern"] in [nil, "", "*"], do: "Any host", else: rule["host_pattern"]
    {rule["id"], title, conditions}
  end

  # The calls a rule let through that waited for a host's highest rate. A
  # pipeline can send a call on to another host than the one its rule matched:
  # that one is named.
  defp held_notes(rule, held) do
    {own, elsewhere} =
      Enum.split_with(held, fn %{"name" => host} ->
        HostPattern.match?(rule["host_pattern"], host)
      end)

    held_words(own, "") ++ Enum.flat_map(elsewhere, &held_words([&1], " at #{&1["name"]}"))
  end

  defp held_words(held, at) do
    times = held |> Enum.map(&(&1["held"] || 0)) |> Enum.sum()
    ms = held |> Enum.map(&(&1["held_ms"] || 0)) |> Enum.sum()

    if times > 0,
      do: ["Held back #{counted(times, "time")}#{at}, #{seconds(ms)} in all"],
      else: []
  end

  # -- the filter ------------------------------------------------------------

  @doc """
  The rows of `sent/1` whose name or a host contains `text`, or only those
  with a failure in them, or only those that took longer than recorded.
  """
  @spec filter_sent([map()], String.t(), boolean(), boolean()) :: [map()]
  def filter_sent(rows, text, only_failed?, only_slower? \\ false) do
    Enum.filter(rows, fn row ->
      contains?([row.name | row.hosts] ++ Enum.flat_map(row.led_to, & &1.hosts), text) and
        (not only_failed? or row.failed > 0 or row.after_failed > 0 or
           Enum.any?(row.led_to, &(&1.failed > 0))) and
        (not only_slower? or row.slower? or Enum.any?(row.led_to, & &1.slower?))
    end)
  end

  @doc "As `filter_sent/4`, of `answers/1`."
  @spec filter_answers([map()], String.t(), boolean(), boolean()) :: [map()]
  def filter_answers(rows, text, only_failed?, only_slower? \\ false) do
    Enum.filter(
      rows,
      &(contains?(&1.hosts, text) and (not only_failed? or &1.failed > 0) and
          (not only_slower? or &1.slower?))
    )
  end

  defp contains?(texts, text) do
    text = text |> String.trim() |> String.downcase()
    Enum.any?(texts, &String.contains?(String.downcase(&1), text))
  end

  # -- the monitor -----------------------------------------------------------

  @doc """
  The monitor's address on this run's exchanges, narrowed by `filters`
  (`methods`, `url`). The monitor shows the last hour unless told otherwise,
  so the address names the run's own time; for one that goes, a range that
  follows it.
  """
  @spec monitor_path(map(), String.t(), map()) :: String.t()
  def monitor_path(run, timezone, filters \\ %{}) do
    %{"monitor_tab" => "http", "simulation" => run.id}
    |> Map.merge(period(run, timezone))
    |> Map.merge(filters)
    |> UrlHelpers.build_current_uri()
  end

  defp period(%{finished_at: nil} = run, _timezone) do
    minutes = duration_s(run) / 60 + 5

    %{
      "time_range" =>
        Enum.find(["60", "480", "1440"], "4320", &(String.to_integer(&1) >= minutes))
    }
  end

  defp period(run, timezone) do
    # The monitor's dates are whole minutes.
    until = DateTime.add(run.finished_at, 60, :second)

    %{
      "time_range" => "custom",
      "date_from" => FilterHelpers.format_datetime_local(run.started_at, timezone),
      "date_to" => FilterHelpers.format_datetime_local(until, timezone)
    }
  end

  defp list(map, key), do: map[key] || []
  defp map(map, key), do: map[key] || %{}
end
