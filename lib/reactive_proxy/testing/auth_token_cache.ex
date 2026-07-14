defmodule ReactiveProxy.Testing.AuthTokenCache do
  @moduledoc """
  In-memory, single-flight cache of access tokens per `{tenant, profile,
  environment}` (025 FR-010/011/013/015).

  A public named ETS table gives probe/replay a lock-free fast path for valid
  tokens. When a token is stale (within the 30s refresh skew) or absent, the
  refresh is serialized through this GenServer: the first caller fetches and
  stores; concurrent callers queue, re-check the cache inside the call, and
  reuse the just-fetched token — so exactly one token request hits the endpoint
  (no thundering herd).

  Tokens are never persisted; a restart re-acquires on first use. Editing,
  disabling, or deleting a profile invalidates its cached tokens via
  `invalidate_profile/1`.
  """

  use GenServer

  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenFetcher

  @table :auth_profile_token_cache
  @skew_seconds 30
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
        GenServer.call(__MODULE__, {:refresh, tenant_id, profile, environment_id}, @call_timeout)
    end
  end

  @doc """
  Forces a fresh fetch regardless of cache state (UI "Fetch token now" / MCP).
  """
  @spec fetch_now(String.t(), AuthProfile.t(), String.t() | nil) ::
          {:ok, token()} | {:error, error()}
  def fetch_now(tenant_id, %AuthProfile{} = profile, environment_id) do
    GenServer.call(__MODULE__, {:force, tenant_id, profile, environment_id}, @call_timeout)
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
  """
  @spec invalidate_profile(String.t()) :: :ok
  def invalidate_profile(profile_id) do
    GenServer.call(__MODULE__, {:invalidate_profile, profile_id})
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
  def handle_call({:refresh, tenant_id, profile, environment_id}, _from, state) do
    key = key(tenant_id, profile.id, environment_id)

    # Double-check: a caller ahead of us in the queue may have just refreshed.
    reply =
      case lookup_valid(key) do
        {:ok, entry} -> {:ok, %{token: entry.token, header_prefix: entry.header_prefix}}
        :stale -> fetch_and_store(key, tenant_id, profile, environment_id)
      end

    {:reply, reply, state}
  end

  def handle_call({:force, tenant_id, profile, environment_id}, _from, state) do
    key = key(tenant_id, profile.id, environment_id)
    {:reply, fetch_and_store(key, tenant_id, profile, environment_id), state}
  end

  def handle_call({:invalidate_profile, profile_id}, _from, state) do
    # Match on the profile_id element of the {tenant, profile, environment} key.
    :ets.select_delete(@table, [
      {{{:"$1", :"$2", :"$3"}, :_}, [{:==, :"$2", profile_id}], [true]}
    ])

    {:reply, :ok, state}
  end

  ## ── internals ───────────────────────────────────────────────────────────

  defp fetch_and_store(key, tenant_id, profile, environment_id) do
    case AuthTokenFetcher.fetch(profile, tenant_id, environment_id) do
      {:ok, %{token: token, expires_at: expires_at, header_prefix: header_prefix}} ->
        entry = %{
          token: token,
          header_prefix: header_prefix,
          expires_at: expires_at,
          fetched_at: DateTime.utc_now(),
          last_result: :ok
        }

        :ets.insert(@table, {key, entry})
        {:ok, %{token: token, header_prefix: header_prefix}}

      {:error, %{detail: detail} = error} ->
        # Never cache a failure as a usable token; record it for status only.
        record_failure(key, detail)
        {:error, error}
    end
  end

  defp record_failure(key, detail) do
    entry =
      case ets_lookup(key) do
        nil ->
          %{
            token: nil,
            header_prefix: nil,
            expires_at: nil,
            fetched_at: DateTime.utc_now(),
            last_result: {:error, detail}
          }

        existing ->
          %{existing | last_result: {:error, detail}}
      end

    :ets.insert(@table, {key, entry})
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
