defmodule AlterneraProxyWeb.ObservatoryLive.ExchangeLink do
  @moduledoc """
  Pure helpers for building "Filter HTTP exchanges by this run" deep
  links from the Observatory run details panels.

  Lives in its own module (rather than as `@doc false` functions on
  `ObservatoryLive`) so the LiveView surface stays focused and these
  functions can be unit-tested without spinning up a LiveView.
  """

  alias AlterneraProxy.Search.QueryBuilder
  alias AlterneraProxy.Search.QueryEncoder

  # Pad the search time window by this many seconds on each side of
  # run.started_at / run.finished_at so we catch exchanges recorded just
  # before/after the run process boundaries (clock skew, async writes).
  @padding_seconds 5

  @doc """
  Build the `/search` URL that filters exchanges by a test run using
  advanced-query mode: an exact match on the run id, scoped to the right
  tenant. The time range is the linking page's own (`current_range`) when
  that contains the run, so following the link keeps the range the reader
  chose; only a range that misses the run, or none, is replaced by a custom
  window bracketing the run's start and finish, so the search does not
  fall back to its default window.

  The condition uses the dedicated search field for `header_name` when one
  exists (`load_test_run_id`), and `headers eq {header_name => run.id}`
  otherwise. A load-test run also leaves out its warmup requests (`Load
  Test Scenario does not contain warmup`): the warmup is tagged with the
  run's id like the measured scenarios, and its cold-start exchanges
  are not the run's numbers. The condition is a row of its own, so it can
  be switched off on the Search page.

  Options narrow the link further:

    * `scenario: name` – only the exchanges of one load-test scenario
      (`Load Test Scenario equals name`, the `x-load-test-scenario` value
      the harness sends, which is the scenario name the metrics carry). It
      replaces the warmup row, which it already excludes.
    * `errors_only: true` – only the exchanges the harness counts as
      failures: a group, any of whose rows matches, of `Status Code >= 300`
      (the harness counts a 2xx alone as a success) and `Termination is not
      Completed` (an exchange that ended without a whole response, which may
      have no status at all).
  """
  @typedoc """
  The time range the page linking is on: its URL params as Search reads
  them, and the bounds they cover (nil for an open end).
  """
  @type current_range :: %{
          params: [{String.t(), String.t()}],
          from: DateTime.t() | nil,
          to: DateTime.t() | nil
        }

  @spec build(
          map(),
          String.t() | nil,
          String.t() | nil,
          String.t(),
          current_range() | nil,
          keyword()
        ) :: String.t()
  def build(run, tenant_id, timezone, header_name, current_range \\ nil, opts \\ []) do
    scope_conditions =
      case Keyword.get(opts, :scenario) do
        name when is_binary(name) and name != "" -> [scenario_condition(name)]
        _all -> warmup_conditions(header_name)
      end

    advanced_query =
      QueryEncoder.encode(%{
        "combinator" => "and",
        "not" => false,
        "enabled" => true,
        "conditions" => [run_id_condition(header_name, to_string(run.id)) | scope_conditions],
        "groups" => if(Keyword.get(opts, :errors_only, false), do: [errors_group()], else: [])
      })

    base =
      [
        {"search_tab", "advanced"},
        {"advanced_query", advanced_query},
        {"row_limit", "1000"}
      ] ++ link_time_params(run, timezone, current_range)

    params =
      if is_binary(tenant_id) and tenant_id != "" do
        [{"tenant_id", tenant_id} | base]
      else
        base
      end

    "/search?" <> URI.encode_query(params)
  end

  # Only a load-test run has scenarios; the load harness tags its warmup
  # with the scenario name "warmup".
  defp warmup_conditions(header_name) do
    case Map.fetch(field_for_header(), header_name) do
      {:ok, "load_test_run_id"} ->
        [
          %{
            "field" => "load_test_scenario",
            "operator" => "not_contains",
            "value" => "warmup",
            "enabled" => true,
            "id" => "warmup-filter"
          }
        ]

      _other ->
        []
    end
  end

  defp scenario_condition(name) do
    %{
      "field" => "load_test_scenario",
      "operator" => "eq",
      "value" => name,
      "enabled" => true,
      "id" => "scenario-filter"
    }
  end

  # What the load harness counts as a failure: anything but a 2xx, or no
  # whole response at all. Those two rows can both be off for one exchange
  # (an aborted one keeps no status), so they are a group of their own,
  # joined by "or".
  defp errors_group do
    %{
      "combinator" => "or",
      "not" => false,
      "enabled" => true,
      "conditions" => [
        %{
          "field" => "status_code",
          "operator" => "gte",
          "value" => "300",
          "enabled" => true,
          "id" => "error-status-filter"
        },
        %{
          "field" => "termination",
          "operator" => "not_eq",
          "value" => "completed",
          "enabled" => true,
          "id" => "error-termination-filter"
        }
      ],
      "groups" => []
    }
  end

  defp link_time_params(run, timezone, %{params: [_ | _] = params} = current) do
    if contains_run?(current, run), do: params, else: time_range_params(run, timezone)
  end

  defp link_time_params(run, timezone, _none), do: time_range_params(run, timezone)

  @doc """
  Whether a range with these bounds (nil for an open end) holds the whole
  run, from its start to its finish, or to now while it runs. A run with
  no start is taken as held: there is nothing to bracket it with instead.
  """
  @spec contains_run?(%{from: DateTime.t() | nil, to: DateTime.t() | nil}, map()) :: boolean()
  def contains_run?(%{from: from, to: to}, run) do
    case run.started_at do
      %DateTime{} = started ->
        finished = run.finished_at || DateTime.utc_now()

        (is_nil(from) or DateTime.compare(started, from) != :lt) and
          (is_nil(to) or DateTime.compare(finished, to) != :gt)

      _unknown ->
        true
    end
  end

  defp run_id_condition(header_name, run_id) do
    base = %{"operator" => "eq", "enabled" => true, "id" => "run-id-filter"}

    case Map.fetch(field_for_header(), header_name) do
      {:ok, field} ->
        Map.merge(base, %{"field" => field, "value" => run_id})

      :error ->
        Map.merge(base, %{
          "field" => "headers",
          "value" => %{"key" => header_name, "value" => run_id}
        })
    end
  end

  @doc """
  Build `time_range`/`date_from`/`date_to` URL params from the run's
  `started_at` and `finished_at`, formatted in the user's local timezone
  (the search page parses them as local time and converts back to UTC).

  For an in-flight run `finished_at` is nil — we use "now" as the upper
  bound so the link is still useful, but the window is frozen at
  link-render time and won't grow.

  Returns `[{"time_range", ""}]` when `started_at` is missing so the
  search page falls back to its blank time range (rather than an
  invalid custom window).
  """
  @spec time_range_params(map(), String.t() | nil) :: [{String.t(), String.t()}]
  def time_range_params(run, timezone) do
    started = run.started_at
    finished = run.finished_at || DateTime.utc_now()

    case {started, finished} do
      {%DateTime{} = from, %DateTime{} = to} ->
        from = DateTime.add(from, -@padding_seconds, :second)
        to = DateTime.add(to, @padding_seconds, :second)

        [
          {"time_range", "custom"},
          {"date_from", local_iso(from, timezone)},
          {"date_to", local_iso(to, timezone)}
        ]

      _ ->
        [{"time_range", ""}]
    end
  end

  # Header name -> the search field that matches it directly, for the headers
  # that have one. A link built through a named field lands on the Search
  # page showing "Load Test Run ID equals <uuid>" rather than a raw
  # headers-key/value pair, so the condition can be read, edited and saved
  # like any other. Headers without a field (the system-test run id) keep the
  # generic `headers eq {key, value}` form. Built per call, not as a module
  # attribute: reading the field catalogue at compile time recompiled this
  # file on every edit to the proxy core.
  defp field_for_header do
    QueryBuilder.load_test_tag_headers()
    |> Enum.flat_map(fn {field, keys} -> Enum.map(keys, &{&1, field}) end)
    |> Map.new()
  end

  defp local_iso(%DateTime{} = utc_dt, timezone) do
    utc_dt
    |> DateTime.shift_zone!(timezone || "UTC")
    |> DateTime.truncate(:second)
    |> Calendar.strftime("%Y-%m-%dT%H:%M:%S")
  end
end
