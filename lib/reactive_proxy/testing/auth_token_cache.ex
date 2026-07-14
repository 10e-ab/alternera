defmodule ReactiveProxy.Testing.AuthTokenCache do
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

  A failed fetch is negatively cached for 30s: `ensure_token/3` returns the
  cached error without re-hitting a known-bad endpoint (`fetch_now/3`
  bypasses this, so an explicit retry is always possible).

  Tokens are never persisted; a restart re-acquires on first use. Editing,
  disabling, or deleting a profile invalidates its cached tokens via
  `invalidate_profile/1`.
  """

  use GenServer

  require Logger

  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenFetcher

  @table :auth_profile_token_cache
  @skew_seconds 30
  @failure_ttl_seconds 30
  # Refresh does an HTTP round-trip through the proxy; allow generous headroom.
  @call_timeout 35_000

  @type token :: %{token: String.t(), header_prefix: String.t()}
  @type error :: %{type: :auth_token_fetch_failed, detail: String.t()}

  ## ── public API ─────────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns a valid token for the profile/environment, fetching (single-flight)
  when the cache is stale or absent.
  """
  @spec ensure_token(String.t(), AuthProfile.t(), String.t() | nil) ::
          {:ok, token()} | {:error, error()}
  def ensure_token(tenant_id, %AuthProfile{} = profile, environment_id) do
    key = key(tenant_id, profile.id, environment_id)

    case lookup_valid(key) do
      {:ok, entry} ->
        {:ok, %{token: entry.token, header_prefix: entry.header_prefix}}

      :stale ->
        call_refresh({:refresh, tenant_id, profile, environment_id})
    end
  end

  @doc """
  Forces a fresh fetch regardless of cache state (UI "Fetch token now" / MCP).
  """
  @spec fetch_now(String.t(), AuthProfile.t(), String.t() | nil) ::
          {:ok, token()} | {:error, error()}
  def fetch_now(tenant_id, %AuthProfile{} = profile, environment_id) do
    call_refresh({:force, tenant_id, profile, environment_id})
  end

  # Callers must always get a loud {:error, _} rather than a bare exit —
  # probes turn it into an auth-failure execution record (FR-019) and
  # LiveViews into a flash, neither of which happens if the caller crashes.
  defp call_refresh(request) do
    GenServer.call(__MODULE__, request, @call_timeout)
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

  ## ── GenServer ──────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # Public so the ensure_token fast path can read from any process; named so
    # readers find it without a pid. Owned by this GenServer — destroyed and
    # recreated empty on crash-restart, which is fine (tokens are re-acquired).
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:refresh, tenant_id, profile, environment_id}, from, state) do
    key = key(tenant_id, profile.id, environment_id)

    # Double-check: a fetch may have completed between the caller's fast-path
    # miss and this call being served.
    case lookup_valid(key) do
      {:ok, entry} ->
        {:reply, {:ok, %{token: entry.token, header_prefix: entry.header_prefix}}, state}

      :stale ->
        case recent_failure(key) do
          {:error, _} = error -> {:reply, error, state}
          nil -> join_or_start_fetch(key, tenant_id, profile, environment_id, from, state)
        end
    end
  end

  def handle_call({:force, tenant_id, profile, environment_id}, from, state) do
    key = key(tenant_id, profile.id, environment_id)
    # Bypasses both the token cache and the negative cache; joins an already
    # in-flight fetch for the same key rather than duplicating it.
    join_or_start_fetch(key, tenant_id, profile, environment_id, from, state)
  end

  # Fetch task finished: store the result and answer everyone parked on it.
  @impl true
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

  ## ── internals ───────────────────────────────────────────────────────────

  # state maps key => %{task_ref: ref, callers: [from]} for in-flight fetches.
  defp join_or_start_fetch(key, tenant_id, profile, environment_id, from, state) do
    case Map.fetch(state, key) do
      {:ok, inflight} ->
        {:noreply, Map.put(state, key, %{inflight | callers: [from | inflight.callers]})}

      :error ->
        task =
          Task.Supervisor.async_nolink(ReactiveProxy.TaskSupervisor, fn ->
            AuthTokenFetcher.fetch(profile, tenant_id, environment_id)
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
      last_result: :ok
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

  defp key(tenant_id, profile_id, environment_id), do: {tenant_id, profile_id, environment_id}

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
