defmodule Alternera.Proxy.ClientUse do
  @moduledoc """
  What every client does at the doors, counted on each node and kept in
  the database once a minute by `ClientUse.Flusher`:

    * calls per client, bucket (`site:<id>` or `forward`) and minute
      (`client_use_minutes`, kept 31 days): the busiest minute, the calls a
      day, the calls a site;
    * refusals per client, bucket, reason and day, with the newest as an
      example (`client_refusals`, kept 90 days);
    * keys nobody has, per tenant, key hash, address and day
      (`client_unknown_keys`, kept 90 days), matched on the client's page
      against the hashes of its removed keys
      (`Accounts.RemovedClientApiKey`);
    * the minute each key last signed a request in (`client_api_keys.last_used_at`).

  A request is counted when it has a client: `auth_info` with a
  `client_id`, and not an internal replay. A request with no client
  (anonymous, a subject of a trusted issuer, a replay) pays a pattern
  match and nothing else.

  ## Cost on the request path

  A call is one `:ets.lookup/2` and one `:atomics.add/3` on a row keyed by
  `{tenant_id, client_id, site, minute}`; the first call of a client in a
  minute also makes the row (`:atomics.new/2`, `:ets.insert_new/2`). Why an
  array and not `:ets.update_counter/4`: every call of one client goes to
  one row, and an update takes that row's lock, so one busy client queues
  every scheduler (`ClientLimits.Quota` measured it). A key's last use is
  one `:ets.lookup/2`, and an `:ets.insert/2` once a minute per key.
  Refusals and unknown keys are counted with `:ets.update_counter/4`:
  they are on the refusal path, which answers 401, 403 or 429 and is
  already the slow one.

  Each table has a row cap (`@max_rows`): past it a new row is not made,
  so a flood of new clients or addresses is still answered but not
  counted until a flush makes room. The flusher logs it. A tenant also
  makes at most 1,000 new unknown-key rows between two flushes, so a
  flood of made-up keys at one tenant cannot fill the table for the
  others.

  The tables are public and owned by `ClientUse.Flusher`. A count made
  while it is not running (before it started, or in a test without it)
  is dropped: the request is answered all the same.
  """

  require Logger

  alias Alternera.Repo

  @calls :client_use_calls
  @refusals :client_use_refusals
  @unknown :client_use_unknown_keys
  @keys :client_use_keys
  @unknown_tenants :client_use_unknown_tenants

  # New unknown-key rows one tenant may make between two flushes, so a
  # flood at one tenant cannot fill `@unknown` for all the others. As many
  # as the database keeps for a tenant in a day (`unknown_keys_per_day`).
  @unknown_per_tenant 1_000

  @max_rows %{
    @calls => 200_000,
    @refusals => 50_000,
    @unknown => 50_000,
    @keys => 100_000
  }

  @typedoc "Where a request was counted: a reverse site's id, or the forward door."
  @type site :: String.t() | :forward

  @reasons %{
    "rate_limited" => :rate_limited,
    "quota_exceeded" => :quota_exceeded,
    "key_ended" => :key_ended,
    "site_not_allowed" => :site_not_allowed
  }

  @typedoc "Why a client's request was refused."
  @type reason :: :rate_limited | :quota_exceeded | :key_ended | :site_not_allowed

  @doc "The node's tables: `{calls, refusals, unknown keys, keys}`."
  @spec tables() :: {atom(), atom(), atom(), atom()}
  def tables, do: {@calls, @refusals, @unknown, @keys}

  @doc """
  The table of new unknown-key rows per tenant and day since the last
  flush, which the flusher owns and empties after each flush.
  """
  @spec unknown_tenants_table() :: atom()
  def unknown_tenants_table, do: @unknown_tenants

  @doc "How many rows a table may hold."
  @spec max_rows(atom()) :: pos_integer()
  def max_rows(table), do: Map.fetch!(@max_rows, table)

  @doc "The site a scope (`ClientLimits.scope/0`) counts at."
  @spec site(map() | :forward) :: site()
  def site(%{site_id: site_id}) when is_binary(site_id), do: site_id
  def site(_scope), do: :forward

  @doc "The bucket a site is stored under: `site:<id>` or `forward`."
  @spec bucket(site()) :: String.t()
  def bucket(:forward), do: "forward"
  def bucket(site_id) when is_binary(site_id), do: "site:" <> site_id

  # ── counting ──────────────────────────────────────────────────────

  @doc """
  Counts one call of the client `auth_info` names at `site`. Anything
  without a client is left alone.
  """
  @spec call(String.t() | nil, site(), map() | nil, integer()) :: :ok
  def call(tenant_id, site, auth_info, now_s \\ System.os_time(:second))

  def call(_tenant_id, _site, %{method: "internal"}, _now_s), do: :ok

  def call(tenant_id, site, %{client_id: client_id}, now_s)
      when is_binary(tenant_id) and is_binary(client_id),
      do: client_call(tenant_id, site, client_id, now_s)

  def call(_tenant_id, _site, _auth_info, _now_s), do: :ok

  @doc "Counts one call of the client `client_id` at `site`."
  @spec client_call(String.t(), site(), String.t(), integer()) :: :ok
  def client_call(tenant_id, site, client_id, now_s \\ System.os_time(:second)) do
    key = {tenant_id, client_id, site, now_s - rem(now_s, 60)}

    case :ets.lookup(@calls, key) do
      [{_key, counter}] ->
        :atomics.add(counter, 1, 1)

      [] ->
        new_call_row(key)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # The client's first call in this minute on this node. Another request
  # can make the row first: then this one adds to that row.
  defp new_call_row(key) do
    if room?(@calls) do
      counter = :atomics.new(1, signed: false)

      if :ets.insert_new(@calls, {key, counter}) do
        :atomics.add(counter, 1, 1)
      else
        # The flusher can drop the other request's row in between (its
        # minute just ended): the call is then lost, never the request.
        case :ets.lookup(@calls, key) do
          [{_key, counter}] -> :atomics.add(counter, 1, 1)
          [] -> :ok
        end
      end
    end
  end

  @doc """
  Counts a refusal of the client `client_id` at `site` for `reason`, from
  `address` (a text or an `:inet` tuple), at `now_s`, which becomes the
  day's example.
  """
  @spec refused(String.t(), site(), String.t(), reason(), term(), integer()) :: :ok
  def refused(tenant_id, site, client_id, reason, address, now_s \\ System.os_time(:second))

  def refused(tenant_id, site, client_id, reason, address, now_s)
      when is_binary(tenant_id) and is_binary(client_id) do
    key = {tenant_id, client_id, site, reason, now_s - rem(now_s, 86_400)}
    add_refusal(@refusals, key, now_s, address_text(address))
  end

  def refused(_tenant_id, _site, _client_id, _reason, _address, _now_s), do: :ok

  @doc """
  Counts a request of `tenant_id` refused for a key nobody has, by the
  key's hash (`Accounts.ClientApiKey.hash/1`) and the address it came
  from. Nothing the request sent but its address is kept.
  """
  @spec unknown_key(String.t(), String.t(), term(), integer()) :: :ok
  def unknown_key(tenant_id, key_hash, address, now_s \\ System.os_time(:second))

  def unknown_key(tenant_id, key_hash, address, now_s)
      when is_binary(tenant_id) and is_binary(key_hash) do
    day = now_s - rem(now_s, 86_400)
    key = {tenant_id, key_hash, address_text(address) || "", day}

    if :ets.member(@unknown, key) or tenant_room?(tenant_id, day),
      do: add_refusal(@unknown, key, now_s, nil),
      else: :ok
  rescue
    ArgumentError -> :ok
  end

  def unknown_key(_tenant_id, _key_hash, _address, _now_s), do: :ok

  # `{key, count, last_at, address}`: the count by `update_counter`, the
  # example written after it. Both on the refusal path.
  defp add_refusal(table, key, now_s, address) do
    if room?(table) or :ets.member(table, key) do
      :ets.update_counter(table, key, {2, 1}, {key, 0, now_s, address})
      :ets.update_element(table, key, [{3, now_s}, {4, address}])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Notes that the key `key_id` signed a request in this minute."
  @spec key_used(String.t(), integer()) :: :ok
  def key_used(key_id, now_s \\ System.os_time(:second)) when is_binary(key_id) do
    minute = now_s - rem(now_s, 60)

    case :ets.lookup(@keys, key_id) do
      [{_key_id, ^minute}] -> :ok
      [_older] -> :ets.insert(@keys, {key_id, minute})
      [] -> if room?(@keys), do: :ets.insert(@keys, {key_id, minute})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Counts a new unknown-key row of the tenant; false once it has made
  # `@unknown_per_tenant` since the last flush.
  defp tenant_room?(tenant_id, day) do
    :ets.update_counter(@unknown_tenants, {tenant_id, day}, {2, 1}, {{tenant_id, day}, 0}) <=
      @unknown_per_tenant
  end

  defp room?(table), do: :ets.info(table, :size) < Map.fetch!(@max_rows, table)

  @doc false
  def address_text(nil), do: nil
  def address_text(address) when is_binary(address), do: address

  def address_text(address) when is_tuple(address) do
    case :inet.ntoa(address) do
      {:error, _} -> nil
      text -> List.to_string(text)
    end
  end

  def address_text(_address), do: nil

  # ── reading ───────────────────────────────────────────────────────

  @calls_a_day_sql """
  SELECT minute::date AS day, SUM(calls)::bigint
  FROM client_use_minutes
  WHERE tenant_id = $1 AND client_id = $2 AND minute >= $3
  GROUP BY 1 ORDER BY 1
  """

  @busiest_sql """
  SELECT bucket, minute, calls FROM client_use_minutes
  WHERE tenant_id = $1 AND client_id = $2 AND minute >= $3
  ORDER BY calls DESC, minute DESC LIMIT 1
  """

  @calls_a_site_sql """
  SELECT bucket, SUM(calls)::bigint FROM client_use_minutes
  WHERE tenant_id = $1 AND client_id = $2 AND minute >= $3
  GROUP BY bucket
  """

  @last_minute_sql """
  SELECT MAX(minute) FROM client_use_minutes WHERE tenant_id = $1 AND client_id = $2
  """

  @refusals_sql """
  SELECT reason, SUM(refused)::bigint, MAX(example_at),
         (ARRAY_AGG(example_address ORDER BY example_at DESC))[1],
         (ARRAY_AGG(bucket ORDER BY example_at DESC))[1]
  FROM client_refusals
  WHERE tenant_id = $1 AND client_id = $2 AND day >= $3
  GROUP BY reason ORDER BY 2 DESC, reason
  """

  @unknown_sql """
  SELECT gone.key_hash, gone.key_hint, gone.removed_at, u.address,
         SUM(u.refused)::bigint, MAX(u.last_at)
  FROM client_unknown_keys u
  JOIN (
    -- An existing client ID and secret can be added and removed again: its
    -- calls count once, against the latest removal.
    SELECT DISTINCT ON (tenant_id, client_id, key_hash)
           tenant_id, client_id, key_hash, key_hint, removed_at
    FROM client_api_keys_removed
    WHERE tenant_id = $1 AND client_id = $2
    ORDER BY tenant_id, client_id, key_hash, removed_at DESC
  ) gone
    ON gone.tenant_id = u.tenant_id AND gone.key_hash = u.key_hash
  WHERE u.tenant_id = $1 AND gone.client_id = $2 AND u.day >= $3
  GROUP BY gone.key_hash, gone.key_hint, gone.removed_at, u.address
  ORDER BY 5 DESC, gone.key_hint, u.address
  """

  @doc """
  The client's calls a day (UTC) over the `days` days up to `now`, today
  included, oldest first, each day there: days without a call are 0. What
  was counted in the current minute is not in yet (it is flushed when the
  minute is over).
  """
  @spec calls_a_day(String.t(), String.t(), pos_integer(), DateTime.t()) ::
          {:ok, [{Date.t(), non_neg_integer()}]} | {:error, term()}
  def calls_a_day(tenant_id, client_id, days \\ 30, now \\ DateTime.utc_now()) do
    today = DateTime.to_date(now)
    first = Date.add(today, 1 - days)
    since = DateTime.new!(first, ~T[00:00:00], "Etc/UTC")

    with {:ok, rows} <- query(@calls_a_day_sql, [uuid(tenant_id), uuid(client_id), since]) do
      counted = Map.new(rows, fn [day, calls] -> {day, calls} end)
      {:ok, for(day <- Date.range(first, today), do: {day, Map.get(counted, day, 0)})}
    end
  end

  @doc """
  The client's busiest minute since `since`, at any one bucket:
  `%{bucket, minute, calls}`, or nil when it made no call.
  """
  @spec busiest_minute(String.t(), String.t(), DateTime.t()) ::
          {:ok, map() | nil} | {:error, term()}
  def busiest_minute(tenant_id, client_id, since) do
    case query(@busiest_sql, [uuid(tenant_id), uuid(client_id), since]) do
      {:ok, [[bucket, minute, calls]]} ->
        {:ok, %{bucket: bucket, minute: utc(minute), calls: calls}}

      {:ok, []} ->
        {:ok, nil}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "The newest minute a call of the client was kept for, or nil (31 days back at most)."
  @spec last_minute(String.t(), String.t()) :: {:ok, DateTime.t() | nil} | {:error, term()}
  def last_minute(tenant_id, client_id) do
    case query(@last_minute_sql, [uuid(tenant_id), uuid(client_id)]) do
      {:ok, [[nil]]} -> {:ok, nil}
      {:ok, [[minute]]} -> {:ok, utc(minute)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "The client's calls since `since`, per bucket."
  @spec calls_a_site(String.t(), String.t(), DateTime.t()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def calls_a_site(tenant_id, client_id, since) do
    with {:ok, rows} <- query(@calls_a_site_sql, [uuid(tenant_id), uuid(client_id), since]) do
      {:ok, Map.new(rows, fn [bucket, calls] -> {bucket, calls} end)}
    end
  end

  @doc """
  The client's refusals from the day `since` on, per reason, most first:
  `%{reason, refused, example_at, example_address, example_bucket}`, the
  example being the newest refusal of the reason.
  """
  @spec refusals(String.t(), String.t(), Date.t()) :: {:ok, [map()]} | {:error, term()}
  def refusals(tenant_id, client_id, %Date{} = since) do
    with {:ok, rows} <- query(@refusals_sql, [uuid(tenant_id), uuid(client_id), since]) do
      {:ok,
       Enum.map(rows, fn [reason, refused, at, address, bucket] ->
         %{
           reason: Map.fetch!(@reasons, reason),
           refused: refused,
           example_at: utc(at),
           example_address: address,
           example_bucket: bucket
         }
       end)}
    end
  end

  @doc """
  Requests refused from the day `since` on for a key nobody has that is
  one of the client's removed keys (matched by hash): `%{key_hash,
  key_hint, removed_at, address, refused, last_at}`, most first.
  """
  @spec unknown_keys(String.t(), String.t(), Date.t()) :: {:ok, [map()]} | {:error, term()}
  def unknown_keys(tenant_id, client_id, %Date{} = since) do
    with {:ok, rows} <- query(@unknown_sql, [uuid(tenant_id), uuid(client_id), since]) do
      {:ok,
       Enum.map(rows, fn [hash, hint, removed_at, address, refused, last_at] ->
         %{
           key_hash: hash,
           key_hint: hint,
           removed_at: utc(removed_at),
           address: address,
           refused: refused,
           last_at: utc(last_at)
         }
       end)}
    end
  end

  defp query(sql, params) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("[ClientUse] could not read the client's use: #{inspect(error)}")
        {:error, error}
    end
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)

  defp utc(%DateTime{} = at), do: DateTime.truncate(at, :second)
  defp utc(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> utc()
end
