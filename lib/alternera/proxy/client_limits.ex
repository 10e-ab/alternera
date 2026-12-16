defmodule Alternera.Proxy.ClientLimits do
  @moduledoc """
  Per-client rate limits and quotas: the usage plan a client is on
  (`ClientLimits.Plans`), counted per client reference and bucket.

  A bucket is what one plan counts apart: `site:<reverse_site_id>` at a
  reverse site, `forward` at the forward door. So a client on one plan has a
  rate and a quota at each site of its own.

  `check/5` counts one request. It checks the quota first without counting
  it (`Quota.peek/4`), then the rate (`Rate.check/4`), then counts the quota
  (`Quota.count/4`): a request the rate refuses takes nothing of the quota,
  and one the quota refuses takes nothing of the rate.

  An internal replay (no client reference) and a client with no plan are not
  counted against a plan. Every request of a client, on a plan or not, is
  counted for its page by `Proxy.ClientUse`: a call when it passes, a
  refusal by reason when it does not.

  Each refusal emits `[:alternera, :client_limits, :refused]` with
  `count: 1` and `tenant_id`, `bucket`, `plan_id` and `reason`.
  """

  require Logger

  alias Alternera.Accounts.Changes.BroadcastClientLimitsChanged
  alias Alternera.IpBlock
  alias Alternera.Plugin.Variables
  alias Alternera.Proxy.ClientLimits.Fields
  alias Alternera.Proxy.ClientLimits.Plans
  alias Alternera.Proxy.ClientLimits.Quota
  alias Alternera.Proxy.ClientLimits.Rate
  alias Alternera.Proxy.ClientLimits.Refusals
  alias Alternera.Proxy.ClientUse
  alias Alternera.Repo

  # A client's usage in the current day and month windows, and its reset.
  @usage_sql """
  SELECT bucket, period, window_start, used FROM client_quota_usage
  WHERE tenant_id = $1 AND client_ref = $2
    AND ((period = 'day' AND window_start = $3) OR (period = 'month' AND window_start = $4))
  """

  @reset_sql """
  DELETE FROM client_quota_usage
  WHERE tenant_id = $1 AND client_ref = $2
    AND ((period = 'day' AND window_start >= $3) OR (period = 'month' AND window_start >= $4))
  """

  # The subjects of one trusted issuer that used most of the current
  # window of one period.
  @subjects_sql """
  SELECT client_ref, SUM(used)::bigint FROM client_quota_usage
  WHERE tenant_id = $1 AND left(client_ref, length($2)) = $2
    AND period = $3 AND window_start = $4
  GROUP BY client_ref ORDER BY 2 DESC, client_ref LIMIT $5
  """

  @typedoc "Where a request is counted: a reverse site's context, or the forward door."
  @type scope :: %{required(:site_id) => String.t(), required(:sign_in) => atom()} | :forward

  @typedoc "Why a request was refused."
  @type reason :: :rate_limited | :quota_exceeded

  @typedoc "Response header fields, names in lower case."
  @type fields :: [{String.t(), String.t()}]

  @doc """
  Counts one request of the client `auth_info` names (or `client_ip`, for an
  anonymous one) at `scope` in `tenant_id`.

    * `:unlimited` when the client is on no plan, or is an internal replay;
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
  (`Proxy.RecordedClient`), the refused ones as well.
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

    # An anonymous client is counted by its address's block
    # (`IpBlock.client_prefix/1`, an IPv6 address by its /64), so rotating
    # through the addresses of one subscriber's prefix is one client.
    counted_address = IpBlock.client_prefix(client_ip) || client_ip

    with client_ref when is_binary(client_ref) <-
           Variables.client_ref(auth_info, counted_address),
         %{} = plan <- Plans.plan_for(plans, tenant_id, scope, auth_info) do
      key = {tenant_id, bucket(scope), client_ref}

      owner = if Keyword.get(opts, :defer_remote, false) and plan.rate, do: Rate.remote_owner(key)

      if owner do
        {{:deferred, %{plan: plan, key: key, scope: scope, owner: owner, address: client_ip}},
         plan.id}
      else
        {run_check(plan, key, scope, Keyword.put(opts, :address, client_ip)), plan.id}
      end
    else
      _ ->
        ClientUse.call(tenant_id, ClientUse.site(scope), auth_info)
        {:unlimited, nil}
    end
  end

  @typedoc "A check `check_with_plan/5` left for `check_deferred/1`."
  @opaque deferred :: %{
            plan: map(),
            key: tuple(),
            scope: scope(),
            owner: node(),
            address: String.t() | tuple() | nil
          }

  @doc """
  Runs a check that `check_with_plan/5` deferred: with `defer_remote: true`
  it answers `{:deferred, deferred}` instead of counting when the client's
  rate is counted on another node, so that the HTTP/2 codec can wait for
  that node in the stream's decision task rather than in the loop that
  serves every stream of the connection. The answer is `check/5`'s.
  """
  @spec check_deferred(deferred()) ::
          {:ok, fields()} | {:refuse, reason(), pos_integer(), fields()}
  def check_deferred(%{plan: plan, key: key, scope: scope, owner: owner} = deferred),
    do: run_check(plan, key, scope, owner: owner, address: Map.get(deferred, :address))

  defp run_check(plan, {tenant_id, _bucket, _client_ref} = key, scope, opts) do
    plan
    |> count(key, opts)
    |> tap(&refused(&1, plan, tenant_id, scope))
    |> tap(&Refusals.record(&1, key))
    |> tap(&client_use(&1, key, scope, Keyword.get(opts, :address)))
  end

  # The client's page counts a passing request as a call and a refused one
  # by its reason (`Proxy.ClientUse`); a subject or an address is no client.
  defp client_use(
         {:refuse, reason, _retry_ms, _fields},
         {tenant_id, _b, "client:" <> id},
         scope,
         address
       ),
       do: ClientUse.refused(tenant_id, ClientUse.site(scope), id, reason, address)

  defp client_use(_result, {tenant_id, _bucket, "client:" <> id}, scope, _address),
    do: ClientUse.client_call(tenant_id, ClientUse.site(scope), id)

  defp client_use(_result, _key, _scope, _address), do: :ok

  defp refused({:refuse, reason, _retry_ms, _fields}, plan, tenant_id, scope) do
    :telemetry.execute([:alternera, :client_limits, :refused], %{count: 1}, %{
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
    case rate_check(plan, table, key, opts) do
      {:ok, state} -> {:ok, state}
      {:refuse, retry_ms, state} -> refuse(plan, :rate_limited, retry_ms, state, quota)
    end
  end

  # A table or a clock in the options (tests) counts on this node; else
  # the key's owner counts it (`Rate.check_owned/2`).
  defp rate_check(plan, table, key, opts) do
    if Keyword.has_key?(opts, :rate) or Keyword.has_key?(opts, :now_us),
      do: Rate.check(table, key, plan.rate, Keyword.get_lazy(opts, :now_us, &Rate.now/0)),
      else: Rate.check_owned(key, plan.rate, Keyword.get(opts, :owner))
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
  Forgets the counts on this node of `client_ref` in `tenant_id`, in every
  bucket: the client starts again with a full burst, no refusals today
  and, until the next flush, a quota counted from the database.
  """
  @spec forget(String.t(), String.t(), keyword()) :: :ok
  def forget(tenant_id, client_ref, opts \\ []) do
    Rate.forget(Keyword.get(opts, :rate, Rate.table()), {tenant_id, :_, client_ref})

    Quota.forget(
      Keyword.get(opts, :quota, Quota.table()),
      {tenant_id, :_, client_ref, :_, :_}
    )

    Refusals.forget(tenant_id, client_ref)
    :ok
  end

  @doc """
  What `client_ref` has used in `tenant_id`'s windows that have not ended,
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
  def usage(tenant_id, client_ref, now \\ DateTime.utc_now()) do
    {day_start, _} = Quota.window(:day, now)
    {month_start, _} = Quota.window(:month, now)

    case Repo.query(@usage_sql, [Ecto.UUID.dump!(tenant_id), client_ref, day_start, month_start]) do
      {:ok, %{rows: rows}} ->
        stored =
          Map.new(rows, fn [bucket, period, _start, used] -> {{bucket, period}, used} end)

        {:ok,
         merge_pending(stored, tenant_id, client_ref, %{
           "day" => day_start,
           "month" => month_start
         })}

      {:error, error} ->
        Logger.error(
          "[ClientLimits] could not read the usage of #{client_ref}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp merge_pending(stored, tenant_id, client_ref, starts) do
    pending =
      for {{_tenant, bucket, _caller, period, start}, pending, _shared} <-
            Quota.rows(Quota.table(), {tenant_id, :_, client_ref, :_, :_}),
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
  Starts `client_ref` again in `tenant_id`: deletes its counts of the
  windows that have not ended and tells every node to forget its own
  (`{:client_limits_reset, tenant_id, client_ref, origin}` on the client
  limits topic, which `ClientLimits.Plans` takes on each node but this
  one, whose counts are forgotten before the call returns). The client gets a
  full burst and an unused quota in every bucket. Not atomic across
  nodes: a flush already under way on another node can write back the
  counts it took before the broadcast arrived.
  """
  @spec reset(String.t(), String.t(), DateTime.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def reset(tenant_id, client_ref, now \\ DateTime.utc_now()) do
    {day_start, _} = Quota.window(:day, now)
    {month_start, _} = Quota.window(:month, now)

    case Repo.query(@reset_sql, [Ecto.UUID.dump!(tenant_id), client_ref, day_start, month_start]) do
      {:ok, %{num_rows: n}} ->
        forget(tenant_id, client_ref)

        case Phoenix.PubSub.broadcast(
               Alternera.PubSub,
               BroadcastClientLimitsChanged.topic(),
               {:client_limits_reset, tenant_id, client_ref, node()}
             ) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error(
              "[ClientLimits] could not tell the nodes to reset #{client_ref}: #{inspect(error)}"
            )
        end

        {:ok, n}

      {:error, error} ->
        Logger.error(
          "[ClientLimits] could not reset the usage of #{client_ref}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  One client's usage as its page shows it, for `plan` (a
  `Accounts.UsagePlan`, or nil): per bucket, what it used of the current
  window of the plan's quota and what is left, and its refusals today over
  every node (`Refusals.today/3`). `buckets` is empty when the plan has no
  quota, or the client used nothing yet.
  """
  @spec client_usage(String.t(), String.t(), map() | nil, DateTime.t()) ::
          {:ok,
           %{
             buckets: [
               %{
                 bucket: String.t(),
                 used: non_neg_integer(),
                 left: non_neg_integer(),
                 window_end: DateTime.t()
               }
             ],
             refusals_today: non_neg_integer()
           }}
          | {:error, term()}
  def client_usage(tenant_id, client_ref, plan, now \\ DateTime.utc_now()) do
    refusals = tenant_id |> Refusals.today([client_ref], now) |> Map.get(client_ref, 0)

    case quota_of(plan) do
      nil ->
        {:ok, %{buckets: [], refusals_today: refusals}}

      {quota, period} ->
        with {:ok, rows} <- usage(tenant_id, client_ref, now) do
          buckets =
            for %{period: ^period} = row <- rows do
              %{
                bucket: row.bucket,
                used: row.used,
                left: max(quota - row.used, 0),
                window_end: row.window_end
              }
            end

          {:ok, %{buckets: buckets, refusals_today: refusals}}
        end
    end
  end

  defp quota_of(%{quota_requests: n, quota_period: period})
       when is_integer(n) and period in [:day, :month],
       do: {n, period}

  defp quota_of(_plan), do: nil

  @doc """
  The `limit` most active callers of trusted issuer `issuer_id` that no
  client maps (client references `subject:<issuer_id>:<subject>`): what each
  used of the current window of `plan`'s quota, summed over its buckets
  (every node's counts up to its last flush, plus this node's since, as
  `usage/3` reads them), and its refusals today. The database picks the
  top `limit` before this node's pending counts are added, so a subject
  whose count is mostly unflushed here can be left out until the next
  flush: the ranking is approximate. Without a quota the subjects
  refused today are listed by refusals alone, since nothing else is counted
  per subject.
  """
  @spec issuer_subjects(String.t(), String.t(), map() | nil, pos_integer(), DateTime.t()) ::
          {:ok,
           [
             %{
               client_ref: String.t(),
               subject: String.t(),
               used: non_neg_integer() | nil,
               refusals_today: non_neg_integer()
             }
           ]}
          | {:error, term()}
  def issuer_subjects(tenant_id, issuer_id, plan, limit \\ 10, now \\ DateTime.utc_now()) do
    prefix = "subject:" <> issuer_id <> ":"
    refusals = Refusals.today(tenant_id, {:prefix, prefix}, now)

    with {:ok, used} <- subjects_used(tenant_id, prefix, quota_of(plan), limit, now) do
      keys = Enum.uniq(Map.keys(used) ++ Map.keys(refusals))

      rows =
        keys
        |> Enum.map(fn key ->
          %{
            client_ref: key,
            subject: String.replace_prefix(key, prefix, ""),
            used: if(quota_of(plan), do: Map.get(used, key, 0)),
            refusals_today: Map.get(refusals, key, 0)
          }
        end)
        |> Enum.sort_by(&{-(&1.used || 0), -&1.refusals_today, &1.subject})
        |> Enum.take(limit)

      {:ok, rows}
    end
  end

  defp subjects_used(_tenant_id, _prefix, nil, _limit, _now), do: {:ok, %{}}

  defp subjects_used(tenant_id, prefix, {_quota, period}, limit, now) do
    {start, _end} = Quota.window(period, now)

    case Repo.query(@subjects_sql, [
           Ecto.UUID.dump!(tenant_id),
           prefix,
           Atom.to_string(period),
           start,
           limit
         ]) do
      {:ok, %{rows: rows}} ->
        stored = Map.new(rows, fn [key, used] -> {key, used} end)

        {:ok,
         Map.merge(stored, pending_by_key(tenant_id, prefix, period, start), fn _key, a, b ->
           a + b
         end)}

      {:error, error} ->
        Logger.error("[ClientLimits] could not read the usage of #{prefix}*: #{inspect(error)}")

        {:error, error}
    end
  end

  # What this node counted since its last flush for the keys starting with
  # `prefix`, in the window starting at `start`, as `usage/3` adds it.
  defp pending_by_key(tenant_id, prefix, period, start) do
    for {{_tenant, _bucket, key, _period, _start}, pending, _shared} <-
          Quota.rows(Quota.table(), {tenant_id, :_, :_, Atom.to_string(period), start}),
        pending > 0,
        String.starts_with?(key, prefix),
        reduce: %{} do
      acc -> Map.update(acc, key, pending, &(&1 + pending))
    end
  end

  @doc """
  The `limit` clients refused most at reverse site `site_id` over the last
  hour, over every node, most first: `[{client_ref, count}]`.
  """
  @spec most_refused(String.t(), String.t(), pos_integer()) :: [{String.t(), pos_integer()}]
  def most_refused(tenant_id, site_id, limit \\ 10),
    do: Refusals.most_refused(tenant_id, bucket(%{site_id: site_id}), limit)
end
