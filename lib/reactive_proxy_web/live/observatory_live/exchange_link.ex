defmodule ReactiveProxyWeb.ObservatoryLive.ExchangeLink do
  @moduledoc """
  Pure helpers for building "Filter HTTP exchanges by this run" deep
  links from the Observatory run details panels.

  Lives in its own module (rather than as `@doc false` functions on
  `ObservatoryLive`) so the LiveView surface stays focused and these
  functions can be unit-tested without spinning up a LiveView.
  """

  alias ReactiveProxy.Search.QueryEncoder

  # Pad the search time window by this many seconds on each side of
  # run.started_at / run.finished_at so we catch exchanges recorded just
  # before/after the run process boundaries (clock skew, async writes).
  @padding_seconds 5

  @doc """
  Build the `/search` URL that filters exchanges by a test run using
  advanced-query mode: an exact `headers eq {<header_name> => run.id}`
  condition, scoped to the right tenant, with a custom date window
  bracketing the run's actual start/finish so the search doesn't fall
  back to the default 5-minute window.
  """
  @spec build(map(), String.t() | nil, String.t() | nil, String.t()) :: String.t()
  def build(run, tenant_id, timezone, header_name) do
    advanced_query =
      QueryEncoder.encode(%{
        "combinator" => "and",
        "not" => false,
        "enabled" => true,
        "conditions" => [
          %{
            "field" => "headers",
            "operator" => "eq",
            "value" => %{
              "key" => header_name,
              "value" => to_string(run.id)
            },
            "enabled" => true,
            "id" => "run-id-filter"
          }
        ],
        "groups" => []
      })

    base =
      [
        {"search_tab", "advanced"},
        {"advanced_query", advanced_query},
        {"row_limit", "1000"}
      ] ++ time_range_params(run, timezone)

    params =
      if is_binary(tenant_id) and tenant_id != "" do
        [{"tenant_id", tenant_id} | base]
      else
        base
      end

    "/search?" <> URI.encode_query(params)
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

  defp local_iso(%DateTime{} = utc_dt, timezone) do
    utc_dt
    |> DateTime.shift_zone!(timezone || "UTC")
    |> DateTime.truncate(:second)
    |> Calendar.strftime("%Y-%m-%dT%H:%M:%S")
  end

  defp local_iso(_, _), do: ""
end
