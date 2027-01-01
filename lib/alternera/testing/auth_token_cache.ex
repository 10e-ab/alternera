defmodule Alternera.Testing.AuthTokenCache do
  @moduledoc """
  In-memory, single-flight cache of access tokens per `{tenant, profile,
  environment}` (025 FR-010/011/013/015).

  A public named ETS table gives probe/replay a lock-free fast path for valid
  tokens. When a token is stale (within the 30s refresh skew) or absent, the
  GenServer coordinates the refresh but never blocks on it: each fetch runs in
  a supervised Task keyed by `{tenant, profile, environment}`, callers for the
  same key park on that one in-flight fetch (single-flight, no thundering
  herd), and independent keys fetch concurrently — one slow token endpoint
  cannot head-of-line-block other tenants or profiles.

  A failed fetch is negatively cached for 30s: `ensure_token/4` returns the
  cached error without re-hitting a known-bad endpoint (`fetch_now/3`
  bypasses this, so an explicit retry is always possible).

  Tokens are never persisted; a restart re-acquires on first use. Editing,
  disabling, or deleting a profile invalidates its cached tokens via
  `invalidate_profile/1`.

  This cache and `AuthHostMatcher`'s are per node, so a change also goes out
  on `"auth_profiles:changes"`, and every node's GenServer drops its copies.
  A node that missed the message, across a partition, catches up on the
  five-minute sweep, which drops what no expiry would ever end: the matcher's
  profile lists and the tokens with no expiry.
  """

  use GenServer

  require Logger

  alias Alternera.StepWait
  alias Alternera.Testing.AuthHeaderWriter
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.AuthTokenFetcher

  @table :auth_profile_token_cache
  @skew_seconds 30
  @failure_ttl_seconds 30
  # Minimum spacing between FORCED fetches (fetch_now) for the same key. fetch_now
  # deliberately bypasses the token/negative cache, so without this a tenant
  # admin or developer (UI "Fetch token now", MCP fetch_auth_profile_token;
  # a log_viewer can force neither) could hammer the tenant's real IdP token
  # endpoint. A single force still goes through; only rapid repeats are
  # coalesced onto the last outcome.
  @force_cooldown_seconds 5
  # A token fetched less than this long ago is not dropped for a 401: a
  # 401 to a token the provider has just issued is the upstream's verdict
  # on the request, not on the token, and dropping it on every such answer
  # let a client that can provoke 401s drive one token request per request.
  @renew_cooldown_ms 5_000
  # Refresh does an HTTP round-trip through the proxy; allow generous headroom.
  @call_timeout 35_000
  @topic "auth_profiles:changes"
  @sweep_ms :timer.minutes(5)

  @type token :: %{token: String.t(), header_prefix: String.t()}
  @type error :: %{type: :auth_token_fetch_failed, detail: String.t()}

  ## ── public API ─────────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns a valid token for the profile/environment, fetching (single-flight)
  when the cache is stale or absent.

  `opts`: `:trace_id`, the trace a fetch this call starts is recorded in
  (`Proxy.TraceContext`): the replay's or probe's that needs the token. A
  caller that joins a fetch already in flight leaves it in the starter's.
  `:scope`, a simulation run's id: the token is kept for that run alone, so a
  token its mocks gave out is never used for ordinary traffic, nor the other
  way round (`drop_scope/1`).
  """
  @spec ensure_token(String.t(), AuthProfile.t(), String.t() | nil, keyword()) ::
          {:ok, token()} | {:error, error()}
  def ensure_token(tenant_id, %AuthProfile{} = profile, environment_id, opts \\ []) do
    tenant_id |> timed_token(profile, environment_id, opts) |> elem(0)
  end

  # `ensure_token/4` with the time it waited on the token service, in µs: 0
  # on a cached token and on a remembered failure, neither of which leaves
  # the proxy. A failure is read here as the refresh would read it, so that
  # the wait timed below is a real fetch.
  defp timed_token(tenant_id, profile, environment_id, opts) do
    scope = Keyword.get(opts, :scope)
    key = key(tenant_id, profile.id, environment_id, scope)

    with :stale <- lookup_valid(key),
         nil <- recent_failure(key) do
      origin = %{trace_id: Keyword.get(opts, :trace_id), scope: scope}

      {time_us, result} =
        :timer.tc(fn ->
          call_refresh({:refresh, tenant_id, profile, environment_id, origin})
        end)

      {result, time_us}
    else
      {:ok, entry} -> {{:ok, %{token: entry.token, header_prefix: entry.header_prefix}}, 0}
      {:error, _detail} = failure -> {failure, 0}
    end
  end

  @doc """
  `headers` (a map or a tuple list) with `profile`'s token as their
  `Authorization` header (`ensure_token/4`, then `AuthHeaderWriter`): the
  one way a replay, a probe and a pipeline's Authorize step attach a
  profile's token. `{:error, detail}` when the token cannot be obtained;
  the caller does not send the request then. `renew: value`, the
  `Authorization` value a call was answered 401 with, drops the cached
  token first when it is still that one, so the service's rejection gets a
  new token: a caller that renewed already leaves the newer token in
  place, and concurrent renewals share one fetch (`ensure_token/4`). A
  token fetched less than 5 seconds ago (`:renew_cooldown_ms`) is kept and
  the renewal answers `{:error, {:recent, detail}}`: the 401 goes to the
  client, and a client that can provoke 401s makes at most one token
  request per 5 seconds. That refusal is logged here once per token, so a
  caller does not log it again. The other options go to `ensure_token/4`.
  """
  @spec authorize(
          map() | [{String.t(), String.t()}],
          String.t(),
          AuthProfile.t(),
          String.t() | nil,
          keyword()
        ) ::
          {:ok, map() | [{String.t(), String.t()}]}
          | {:error, String.t() | {:recent, String.t()}}
  def authorize(headers, tenant_id, %AuthProfile{} = profile, environment_id, opts \\ []) do
    headers |> authorize_timed(tenant_id, profile, environment_id, opts) |> elem(0)
  end

  @doc """
  `authorize/5` with the time it waited on the token service, in µs, for a
  pipeline step's outbound time (`Pipelines.StepOutcomes.outbound_time/1`):
  0 when nothing left the proxy, a cached token or a remembered failure.
  """
  @spec authorize_timed(
          map() | [{String.t(), String.t()}],
          String.t(),
          AuthProfile.t(),
          String.t() | nil,
          keyword()
        ) ::
          {{:ok, map() | [{String.t(), String.t()}]}
           | {:error, String.t() | {:recent, String.t()}}, non_neg_integer()}
  def authorize_timed(headers, tenant_id, %AuthProfile{} = profile, environment_id, opts \\ []) do
    {rejected, opts} = Keyword.pop(opts, :renew)

    key = key(tenant_id, profile.id, environment_id, opts[:scope])

    case rejected && drop_rejected(key, rejected) do
      {:recent, first?} ->
        # Once per fetched token: a client that provokes 401s must not
        # write one line per request.
        if first?,
          do:
            Logger.warning(
              "[AuthTokenCache] not renewing auth profile #{profile.id} in tenant " <>
                "#{tenant_id}: the rejected token was fetched less than " <>
                "#{renew_cooldown_ms()} ms ago (said once for this token)"
            )

        {{:error,
          {:recent,
           "the rejected token was fetched less than #{renew_cooldown_ms()} ms ago, " <>
             "so the 401 is taken as the answer to the request"}}, 0}

      _dropped_or_none ->
        timed_token_header(headers, tenant_id, profile, environment_id, opts)
    end
  end

  defp timed_token_header(headers, tenant_id, profile, environment_id, opts) do
    case timed_token(tenant_id, profile, environment_id, opts) do
      {{:ok, %{token: token, header_prefix: prefix}}, time_us} ->
        value = AuthHeaderWriter.header_value(prefix, token)
        {{:ok, AuthHeaderWriter.put_authorization(headers, value)}, time_us}

      {{:error, %{detail: detail}}, time_us} ->
        {{:error, detail}, time_us}
    end
  end

  @doc """
  Forces a fresh fetch regardless of cache state (UI "Fetch token now" / MCP).
  """
  @spec fetch_now(String.t(), AuthProfile.t(), String.t() | nil) ::
          {:ok, token()} | {:error, error()}
  def fetch_now(tenant_id, %AuthProfile{} = profile, environment_id) do
    call_refresh({:force, tenant_id, profile, environment_id, %{trace_id: nil, scope: nil}})
  end

  # Callers must always get a loud {:error, _} rather than a bare exit —
  # probes turn it into an auth-failure execution record (FR-019) and
  # LiveViews into a flash, neither of which happens if the caller crashes.
  defp call_refresh(request) do
    StepWait.call(__MODULE__, request, @call_timeout)
  catch
    :exit, reason ->
      Logger.error("[AuthTokenCache] token refresh call failed: #{inspect(reason)}")
      {:error, %{type: :auth_token_fetch_failed, detail: "token refresh unavailable"}}
  end

  @doc """
  Read-only cache status for UI/MCP; never triggers a fetch.
  """
  @spec status(String.t(), String.t(), String.t() | nil) :: %{
          state: :valid | :expired | :none,
          expires_at: DateTime.t() | nil,
          fetched_at: DateTime.t() | nil,
          last_result: :ok | {:error, String.t()} | nil
        }
  def status(tenant_id, profile_id, environment_id) do
    case ets_lookup(key(tenant_id, profile_id, environment_id)) do
      nil ->
        %{state: :none, expires_at: nil, fetched_at: nil, last_result: nil}

      entry ->
        %{
          state: state_of(entry),
          expires_at: entry.expires_at,
          fetched_at: entry.fetched_at,
          last_result: entry.last_result
        }
    end
  end

  @doc """
  Removes all cache entries for a profile across environments (FR-015).

  Operates directly on the public ETS table (no GenServer round-trip) so
  callers — notably AuthProfile's after_transaction hooks — never block
  behind an in-flight token fetch.
  """
  @spec invalidate_profile(String.t()) :: :ok
  def invalidate_profile(profile_id) do
    if :ets.info(@table) != :undefined do
      # Match on the profile_id element of the {tenant, profile, environment} key.
      :ets.select_delete(@table, [
        {{{:"$1", :"$2", :"$3"}, :_}, [{:==, :"$2", profile_id}], [true]}
      ])
    end

    :ok
  end

  @doc "Drops the tokens kept for a simulation run (`ensure_token/4`'s `:scope`)."
  @spec drop_scope(String.t()) :: :ok
  def drop_scope(scope) do
    if :ets.info(@table) != :undefined,
      do: :ets.match_delete(@table, {{:_, :_, {:_, scope}}, :_})

    :ok
  end

  @doc """
  Tells the other nodes a profile changed: they drop its tokens and the
  tenant's profile list. Called by `AuthProfile` once the change has committed.
  """
  @spec broadcast_changed(String.t(), String.t()) :: :ok
  def broadcast_changed(tenant_id, profile_id) do
    broadcast({:auth_profile_changed, tenant_id, profile_id})
  end

  @doc """
  Tells the other nodes a refresh token rotated: they drop the tenant's
  profile list and keep their access tokens.
  """
  @spec broadcast_rotated(String.t()) :: :ok
  def broadcast_rotated(tenant_id) do
    broadcast({:auth_profile_rotated, tenant_id})
  end

  # A broadcast that fails leaves the other nodes stale until the sweep; the
  # write itself stands.
  defp broadcast(message) do
    Phoenix.PubSub.broadcast_from(Alternera.PubSub, self(), @topic, message)
    :ok
  rescue
    error ->
      Logger.error(
        "[AuthTokenCache] Could not broadcast #{inspect(message)}: #{Exception.message(error)}"
      )

      :ok
  end

  ## ── GenServer ──────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # Public so the ensure_token fast path can read from any process; named so
    # readers find it without a pid. Owned by this GenServer — destroyed and
    # recreated empty on crash-restart, which is fine (tokens are re-acquired).
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    end

    Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:refresh, tenant_id, profile, environment_id, origin}, from, state) do
    key = key(tenant_id, profile.id, environment_id, origin.scope)

    # Double-check: a fetch may have completed between the caller's fast-path
    # miss and this call being served.
    case lookup_valid(key) do
      {:ok, entry} ->
        {:reply, {:ok, %{token: entry.token, header_prefix: entry.header_prefix}}, state}

      :stale ->
        case recent_failure(key) do
          {:error, _} = error ->
            {:reply, error, state}

          nil ->
            join_or_start_fetch(
              key,
              {tenant_id, profile, environment_id, origin.trace_id},
              from,
              state
            )
        end
    end
  end

  def handle_call({:force, tenant_id, profile, environment_id, origin}, from, state) do
    key = key(tenant_id, profile.id, environment_id, origin.scope)

    # Bypasses the token/negative cache, but rate-limited: a forced fetch within
    # @force_cooldown_seconds of the previous one returns that outcome instead of
    # hitting the IdP again. Otherwise stamp the attempt and fetch (joining an
    # already in-flight fetch for the same key rather than duplicating it).
    if within_force_cooldown?(key) do
      {:reply, force_cooldown_reply(key), state}
    else
      stamp_forced(key)
      join_or_start_fetch(key, {tenant_id, profile, environment_id, origin.trace_id}, from, state)
    end
  end

  @impl true
  def handle_info({:auth_profile_changed, tenant_id, profile_id}, state) do
    invalidate_profile(profile_id)
    AuthHostMatcher.invalidate(tenant_id)
    {:noreply, state}
  end

  def handle_info({:auth_profile_rotated, tenant_id}, state) do
    AuthHostMatcher.invalidate(tenant_id)
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    AuthHostMatcher.invalidate_all()
    drop_tokens_without_expiry()
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  # Fetch task finished: store the result and answer everyone parked on it.
  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case pop_inflight(state, ref) do
      nil ->
        {:noreply, state}

      {key, callers, state} ->
        reply = store_result(key, result)
        Enum.each(callers, &GenServer.reply(&1, reply))
        {:noreply, state}
    end
  end

  # Fetch task crashed: fail loudly to everyone parked on it.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case pop_inflight(state, ref) do
      nil ->
        {:noreply, state}

      {key, callers, state} ->
        Logger.error(
          "[AuthTokenCache] token fetch task crashed for #{inspect(key)}: " <>
            inspect(reason)
        )

        detail = "token fetch crashed: #{inspect(reason)}"
        record_failure(key, detail)
        error = {:error, %{type: :auth_token_fetch_failed, detail: detail}}
        Enum.each(callers, &GenServer.reply(&1, error))
        {:noreply, state}
    end
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "AuthTokenCache ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  ## ── internals ───────────────────────────────────────────────────────────

  # state maps key => %{task_ref: ref, callers: [from]} for in-flight fetches.
  # A fetch started here is recorded in the starting caller's trace; a caller
  # that joins it is not linked (spec 054 FR-013).
  defp join_or_start_fetch(key, {tenant_id, profile, environment_id, trace_id}, from, state) do
    case Map.fetch(state, key) do
      {:ok, inflight} ->
        {:noreply, Map.put(state, key, %{inflight | callers: [from | inflight.callers]})}

      :error ->
        task =
          Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
            AuthTokenFetcher.fetch(profile, tenant_id, environment_id, trace_id: trace_id)
          end)

        {:noreply, Map.put(state, key, %{task_ref: task.ref, callers: [from]})}
    end
  end

  defp pop_inflight(state, ref) do
    case Enum.find(state, fn {_key, %{task_ref: task_ref}} -> task_ref == ref end) do
      nil -> nil
      {key, %{callers: callers}} -> {key, callers, Map.delete(state, key)}
    end
  end

  defp store_result(key, {:ok, %{token: token, expires_at: expires_at, header_prefix: prefix}}) do
    entry = %{
      token: token,
      header_prefix: prefix,
      expires_at: expires_at,
      fetched_at: DateTime.utc_now(),
      last_result: :ok,
      # Carry the force-cooldown stamp across a successful store so repeated
      # fetch_now calls stay throttled even after the token was refreshed.
      forced_at: forced_at(key)
    }

    :ets.insert(@table, {key, entry})
    {:ok, %{token: token, header_prefix: prefix}}
  end

  defp store_result(key, {:error, %{detail: detail} = error}) do
    # Never cache a failure as a usable token; record it for status display
    # and the negative cache.
    record_failure(key, detail)
    {:error, error}
  end

  defp record_failure(key, detail) do
    base =
      ets_lookup(key) ||
        %{token: nil, header_prefix: nil, expires_at: nil, fetched_at: DateTime.utc_now()}

    entry =
      base
      |> Map.put(:last_result, {:error, detail})
      |> Map.put(:failed_at, DateTime.utc_now())

    :ets.insert(@table, {key, entry})
  end

  # Within @failure_ttl_seconds of a failed fetch (and with no valid token),
  # ensure_token returns the cached error instead of hammering a known-bad
  # endpoint. fetch_now bypasses this so explicit retries always go through.
  defp recent_failure(key) do
    case ets_lookup(key) do
      %{last_result: {:error, detail}, failed_at: %DateTime{} = failed_at} = entry ->
        if not valid?(entry) and
             DateTime.diff(DateTime.utc_now(), failed_at, :second) < @failure_ttl_seconds do
          {:error, %{type: :auth_token_fetch_failed, detail: detail}}
        end

      _ ->
        nil
    end
  end

  ## ── forced-fetch cooldown (fetch_now rate limit) ─────────────────────────

  defp forced_at(key) do
    case ets_lookup(key) do
      %{forced_at: %DateTime{} = at} -> at
      _ -> nil
    end
  end

  defp within_force_cooldown?(key) do
    case forced_at(key) do
      %DateTime{} = at -> DateTime.diff(DateTime.utc_now(), at, :second) < @force_cooldown_seconds
      nil -> false
    end
  end

  # Record that a forced fetch is starting now, preserving any existing cached
  # token/status so the fast path and status/3 keep working while it runs.
  defp stamp_forced(key) do
    base =
      ets_lookup(key) ||
        %{token: nil, header_prefix: nil, expires_at: nil, fetched_at: nil, last_result: nil}

    :ets.insert(@table, {key, Map.put(base, :forced_at, DateTime.utc_now())})
  end

  # A forced fetch suppressed by the cooldown returns the most recent outcome:
  # the valid token if we have one, else the last error, else a throttle notice.
  defp force_cooldown_reply(key) do
    case ets_lookup(key) do
      %{} = entry ->
        cond do
          valid?(entry) ->
            {:ok, %{token: entry.token, header_prefix: entry.header_prefix, suppressed: true}}

          match?({:error, _}, Map.get(entry, :last_result)) ->
            {:error, %{type: :auth_token_fetch_failed, detail: elem(entry.last_result, 1)}}

          true ->
            throttled_error()
        end

      _ ->
        throttled_error()
    end
  end

  defp throttled_error do
    {:error,
     %{type: :auth_token_fetch_failed, detail: "token fetch rate-limited; try again shortly"}}
  end

  defp lookup_valid(key) do
    case ets_lookup(key) do
      nil -> :stale
      entry -> if valid?(entry), do: {:ok, entry}, else: :stale
    end
  end

  defp valid?(%{token: token, expires_at: expires_at}) when is_binary(token) do
    case expires_at do
      nil -> true
      %DateTime{} -> DateTime.compare(DateTime.utc_now(), skewed(expires_at)) == :lt
    end
  end

  defp valid?(_entry), do: false

  defp state_of(entry) do
    cond do
      valid?(entry) -> :valid
      is_binary(entry.token) -> :expired
      true -> :none
    end
  end

  defp skewed(expires_at), do: DateTime.add(expires_at, -@skew_seconds, :second)

  defp key(tenant_id, profile_id, environment_id, scope \\ nil)

  defp key(tenant_id, profile_id, environment_id, nil),
    do: {tenant_id, profile_id, environment_id}

  defp key(tenant_id, profile_id, environment_id, scope),
    do: {tenant_id, profile_id, {environment_id, scope}}

  # Deletes the cached entry only while it still holds the rejected token
  # (`delete_object` compares the whole entry), so a token another caller
  # fetched since stays. A rejected token fetched within
  # `renew_cooldown_ms/0` stays too, and the answer is `{:recent, first?}`:
  # the renewal is refused rather than fetching again.
  defp drop_rejected(key, rejected) do
    case ets_lookup(key) do
      %{token: token} = entry when is_binary(token) ->
        cond do
          AuthHeaderWriter.header_value(Map.get(entry, :header_prefix), token) != rejected ->
            :ok

          recently_fetched?(entry) ->
            {:recent, first_refusal?(key, entry)}

          true ->
            :ets.delete_object(@table, {key, entry})
            :ok
        end

      _none ->
        :ok
    end
  end

  # Whether this is the first renewal refused for the token `entry` holds:
  # a `{:renew_refused, key}` row remembers the fetch time of the last token
  # one was refused for. One row per profile and environment, never more.
  defp first_refusal?(key, entry) do
    fetched_at = Map.get(entry, :fetched_at)

    case :ets.lookup(@table, {:renew_refused, key}) do
      [{_row, ^fetched_at}] ->
        false

      _none ->
        :ets.insert(@table, {{:renew_refused, key}, fetched_at})
        true
    end
  end

  defp recently_fetched?(%{fetched_at: %DateTime{} = fetched_at}),
    do: DateTime.diff(DateTime.utc_now(), fetched_at, :millisecond) < renew_cooldown_ms()

  defp recently_fetched?(_entry), do: false

  defp renew_cooldown_ms do
    :alternera
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:renew_cooldown_ms, @renew_cooldown_ms)
  end

  # Only real tokens: a failure or a forced-fetch stamp also has a nil expiry, and
  # dropping one would end its cooldown early.
  defp drop_tokens_without_expiry do
    :ets.select_delete(@table, [
      {{:_, %{expires_at: nil, token: :"$1"}}, [{:"=/=", :"$1", nil}], [true]}
    ])
  end

  defp ets_lookup(key) do
    case :ets.info(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, key) do
          [{^key, entry}] -> entry
          [] -> nil
        end
    end
  end
end
