defmodule AlterneraProxy.Proxy.CallerLimits do
  @moduledoc """
  Per-caller rate limits and quotas: the usage plan a caller is on
  (`CallerLimits.Plans`), counted per caller key and bucket.

  A bucket is what one plan counts apart: `site:<reverse_site_id>` at a
  reverse site, `forward` at the forward door. So a caller on one plan has a
  rate and a quota at each site of its own.

  `check/5` counts one request. It checks the quota first without counting
  it (`Quota.peek/4`), then the rate (`Rate.check/4`), then counts the quota
  (`Quota.count/4`): a request the rate refuses takes nothing of the quota,
  and one the quota refuses takes nothing of the rate.

  An internal replay (no caller key) and a caller with no plan are not
  counted.

  Each refusal emits `[:alternera_proxy, :caller_limits, :refused]` with
  `count: 1` and `tenant_id`, `bucket`, `plan_id` and `reason`.
  """

  require Logger

  alias AlterneraProxy.Accounts.Changes.BroadcastCallerLimitsChanged
  alias AlterneraProxy.Plugin.Variables
  alias AlterneraProxy.Proxy.CallerLimits.Fields
  alias AlterneraProxy.Proxy.CallerLimits.Plans
  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias AlterneraProxy.Proxy.CallerLimits.Rate
  alias AlterneraProxy.Repo

  # A caller's usage in the current day and month windows, and its reset.
  @usage_sql """
  SELECT bucket, period, window_start, used FROM caller_quota_usage
  WHERE tenant_id = $1 AND caller_key = $2
    AND ((period = 'day' AND window_start = $3) OR (period = 'month' AND window_start = $4))
  """

  @reset_sql """
  DELETE FROM caller_quota_usage
  WHERE tenant_id = $1 AND caller_key = $2
    AND ((period = 'day' AND window_start >= $3) OR (period = 'month' AND window_start >= $4))
  """

  @typedoc "Where a request is counted: a reverse site's context, or the forward door."
  @type scope :: %{required(:site_id) => String.t(), required(:sign_in) => atom()} | :forward

  @typedoc "Why a request was refused."
  @type reason :: :rate_limited | :quota_exceeded

  @typedoc "Response header fields, names in lower case."
  @type fields :: [{String.t(), String.t()}]

  @doc """
  Counts one request of the caller `auth_info` names (or `client_ip`, for an
  anonymous one) at `scope` in `tenant_id`.

    * `:unlimited` when the caller is on no plan, or is an internal replay;
    * `{:ok, fields}` when it passes: `RateLimit-Policy` and `RateLimit`
      fields the codec adds to the response if the site asks for them;
    * `{:refuse, reason, retry_after_ms, fields}` when it does not: the
      fields again, with `Retry-After`.

  Options, for tests: `:plans`, `:rate` and `:quota` tables, `:now_us`
  (monotonic microseconds) and `:now` (a `DateTime`).
  """
  @spec check(String.t() | nil, scope(), map() | nil, String.t() | tuple() | nil, keyword()) ::
          :unlimited | {:ok, fields()} | {:refuse, reason(), pos_integer(), fields()}
  def check(tenant_id, scope, auth_info, client_ip, opts \\ []),
    do: tenant_id |> check_with_plan(scope, auth_info, client_ip, opts) |> elem(0)

  @doc """
  `check/5`, with the id of the plan the request was counted against (nil
  when it was not counted): the codecs record it on the exchange
  (`Proxy.RecordedCaller`), the refused ones as well.
  """
  @spec check_with_plan(
          String.t() | nil,
          scope(),
          map() | nil,
          String.t() | tuple() | nil,
          keyword()
        ) ::
          {:unlimited | {:ok, fields()} | {:refuse, reason(), pos_integer(), fields()},
           String.t() | nil}
  def check_with_plan(tenant_id, scope, auth_info, client_ip, opts \\ []) do
    plans = Keyword.get(opts, :plans, Plans.table())

    with caller_key when is_binary(caller_key) <- Variables.caller_key(auth_info, client_ip),
         %{} = plan <- Plans.plan_for(plans, tenant_id, scope, auth_info) do
      result =
        plan
        |> count({tenant_id, bucket(scope), caller_key}, opts)
        |> tap(&refused(&1, plan, tenant_id, scope))

      {result, plan.id}
    else
      _ -> {:unlimited, nil}
    end
  end

  defp refused({:refuse, reason, _retry_ms, _fields}, plan, tenant_id, scope) do
    :telemetry.execute([:alternera_proxy, :caller_limits, :refused], %{count: 1}, %{
      tenant_id: tenant_id,
      bucket: bucket(scope),
      plan_id: plan.id,
      reason: reason
    })
  end

  defp refused(_result, _plan, _tenant_id, _scope), do: :ok

  @doc "The bucket a scope counts in."
  @spec bucket(scope()) :: String.t()
  def bucket(:forward), do: "forward"
  def bucket(%{site_id: site_id}), do: "site:" <> site_id

  defp count(plan, key, opts) do
    quota_table = Keyword.get(opts, :quota, Quota.table())
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, quota} <- peek_quota(plan, quota_table, key, now),
         {:ok, rate} <- check_rate(plan, Keyword.get(opts, :rate, Rate.table()), key, opts, quota),
         {:ok, quota} <- count_quota(plan, quota_table, key, now, rate) do
      {:ok, Fields.build(plan, rate, quota)}
    end
  end

  defp peek_quota(%{quota: nil}, _table, _key, _now), do: {:ok, nil}

  defp peek_quota(plan, table, key, now) do
    case Quota.peek(table, key, plan.quota, now) do
      {:ok, state} -> {:ok, state}
      {:refuse, retry_ms, state} -> refuse(plan, :quota_exceeded, retry_ms, nil, state)
    end
  end

  defp check_rate(%{rate: nil}, _table, _key, _opts, _quota), do: {:ok, nil}

  defp check_rate(plan, table, key, opts, quota) do
    now_us = Keyword.get_lazy(opts, :now_us, &Rate.now/0)

    case Rate.check(table, key, plan.rate, now_us) do
      {:ok, state} -> {:ok, state}
      {:refuse, retry_ms, state} -> refuse(plan, :rate_limited, retry_ms, state, quota)
    end
  end

  defp count_quota(%{quota: nil}, _table, _key, _now, _rate), do: {:ok, nil}

  defp count_quota(plan, table, key, now, rate) do
    case Quota.count(table, key, plan.quota, now) do
      {:ok, state} -> {:ok, state}
      {:refuse, retry_ms, state} -> refuse(plan, :quota_exceeded, retry_ms, rate, state)
    end
  end

  defp refuse(plan, reason, retry_ms, rate, quota),
    do:
      {:refuse, reason, retry_ms,
       Fields.build(plan, rate, quota) ++ [Fields.retry_after(retry_ms)]}

  @doc """
  Forgets the counts on this node of `caller_key` in `tenant_id`, in every
  bucket: the caller starts again with a full burst and, until the next
  flush, a quota counted from the database.
  """
  @spec forget(String.t(), String.t(), keyword()) :: :ok
  def forget(tenant_id, caller_key, opts \\ []) do
    Rate.forget(
      Keyword.get(opts, :rate, Rate.table()),
      &match?({^tenant_id, _bucket, ^caller_key}, &1)
    )

    Quota.forget(
      Keyword.get(opts, :quota, Quota.table()),
      &match?({^tenant_id, _bucket, ^caller_key, _period, _start}, &1)
    )

    :ok
  end

  @doc """
  What `caller_key` has used in `tenant_id`'s windows that have not ended,
  per bucket and period: the total the database holds (every node's counts
  up to its last flush) plus what this node counted since. It can read
  one high: a request refused just after a flush took its count is
  already in the database total.
  """
  @spec usage(String.t(), String.t(), DateTime.t()) ::
          {:ok,
           [
             %{
               bucket: String.t(),
               period: :day | :month,
               window_start: DateTime.t(),
               window_end: DateTime.t(),
               used: non_neg_integer()
             }
           ]}
          | {:error, term()}
  def usage(tenant_id, caller_key, now \\ DateTime.utc_now()) do
    {day_start, _} = Quota.window(:day, now)
    {month_start, _} = Quota.window(:month, now)

    case Repo.query(@usage_sql, [Ecto.UUID.dump!(tenant_id), caller_key, day_start, month_start]) do
      {:ok, %{rows: rows}} ->
        stored =
          Map.new(rows, fn [bucket, period, _start, used] -> {{bucket, period}, used} end)

        {:ok,
         merge_pending(stored, tenant_id, caller_key, %{
           "day" => day_start,
           "month" => month_start
         })}

      {:error, error} ->
        Logger.error(
          "[CallerLimits] could not read the usage of #{caller_key}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp merge_pending(stored, tenant_id, caller_key, starts) do
    pending =
      for {{^tenant_id, bucket, ^caller_key, period, start}, pending, _shared} <-
            :ets.tab2list(Quota.table()),
          starts[period] == start,
          reduce: %{} do
        acc -> Map.update(acc, {bucket, period}, pending, &(&1 + pending))
      end

    stored
    |> Map.merge(pending, fn _key, used, here -> used + here end)
    |> Enum.map(fn {{bucket, period}, used} ->
      period = String.to_existing_atom(period)
      {start, stop} = Quota.window(period, starts[Atom.to_string(period)])
      %{bucket: bucket, period: period, window_start: start, window_end: stop, used: used}
    end)
    |> Enum.sort_by(&{&1.bucket, &1.period})
  end

  @doc """
  Starts `caller_key` again in `tenant_id`: deletes its counts of the
  windows that have not ended and tells every node to forget its own
  (`{:caller_limits_reset, tenant_id, caller_key}` on the caller limits
  topic, which `CallerLimits.Plans` takes on each node). The caller gets a
  full burst and an unused quota in every bucket. Not atomic across
  nodes: a flush already under way on another node can write back the
  counts it took before the broadcast arrived.
  """
  @spec reset(String.t(), String.t(), DateTime.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def reset(tenant_id, caller_key, now \\ DateTime.utc_now()) do
    {day_start, _} = Quota.window(:day, now)
    {month_start, _} = Quota.window(:month, now)

    case Repo.query(@reset_sql, [Ecto.UUID.dump!(tenant_id), caller_key, day_start, month_start]) do
      {:ok, %{num_rows: n}} ->
        forget(tenant_id, caller_key)

        case Phoenix.PubSub.broadcast(
               AlterneraProxy.PubSub,
               BroadcastCallerLimitsChanged.topic(),
               {:caller_limits_reset, tenant_id, caller_key}
             ) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error(
              "[CallerLimits] could not tell the nodes to reset #{caller_key}: #{inspect(error)}"
            )
        end

        {:ok, n}

      {:error, error} ->
        Logger.error(
          "[CallerLimits] could not reset the usage of #{caller_key}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
