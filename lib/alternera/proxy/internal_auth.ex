defmodule Alternera.Proxy.InternalAuth do
  @moduledoc """
  Single-use, short-lived tokens that authenticate in-process callers which
  loop a request back through the proxy on loopback — the Replay and Probe
  executors.

  These callers can't rely on IP-based tenant attribution: loopback
  (`127.0.0.1`) maps to whatever tenant owns that proxy IP (typically
  "Localhost"), not the tenant whose exchange is being replayed. Instead the
  caller mints a token bound to the exact tenant (and a `record_exchange`
  flag), and presents it to the proxy as:

      Proxy-Authorization: Internal <token>

  `Authenticator` consumes the token — once, on a loopback connection only —
  resolving the tenant and recording preference for that one request. The
  token is then spent, so it can't be replayed.

  Backed by a `:private` ETS table owned by this GenServer. Both `issue/2`
  and `consume/1` route through the GenServer so the table needs no shared
  access — a `:public` table would let any process in the VM forge a token
  (`:ets.insert`) or consume one out from under the legitimate caller
  (`:ets.take`). `consume/1` uses `:ets.take/2` for atomic single-use
  semantics; a periodic sweep evicts tokens that were issued but never
  consumed before their TTL elapsed.
  """

  use GenServer

  require Logger

  @table :internal_auth_tokens

  # Tokens are minted immediately before the loopback request is sent, so a
  # short window is plenty. Long enough to absorb scheduling/connect latency.
  @default_ttl_ms 30_000

  # Sweep cadence for abandoned (issued-but-not-consumed) tokens.
  @sweep_interval_ms 60_000

  @type payload :: %{
          required(:tenant_id) => String.t(),
          required(:record_exchange) => boolean(),
          required(:redact_credentials) => boolean(),
          optional(:trace_id) => String.t(),
          optional(:environment) => %{id: String.t() | nil},
          optional(:assistant_traffic) => true,
          optional(:remote) => true,
          optional(:token_fetch) => %{profile_id: String.t(), environment_id: String.t() | nil}
        }

  ## ── public API ─────────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Mint a single-use token bound to `tenant_id`.

  Options:
    * `:record_exchange` — whether the replayed request should be recorded as
      a new exchange (default `true`).
    * `:redact_credentials` — the request carries credentials (an auth-profile
      token fetch): the recorded exchange has them redacted (default `false`).
    * `:trace_id` — the trace the request is recorded in
      (`Proxy.TraceContext`): a replay or probe and the token fetch it
      needed share one. Left out when nil.
    * `:token_fetch` — the request is an auth profile's token fetch
      (`Testing.AuthTokenFetcher`): `%{profile_id: _, environment_id: _}`,
      the token it fetches. A pipeline call on that exchange that needs the
      same token fails instead of waiting for it (`Plugins.Request`). Left
      out when nil.
    * `:environment` — the environment id the request runs in, or nil for
      none, chosen by whoever sends it (a replay, `Proxy.ReplayExecutor`)
      over the one sign-in would resolve (`Proxy.RequestEnvironment.put/2`).
      Left out when the option is not given.
    * `:assistant_traffic` — the request is one of the assistant's own model
      calls (`Alternera.AssistantTraffic`): recorded with the marker and
      its keys masked, and passed by the tenant's pipelines and mocks.
    * `:reusable` — the token signs in every connection that presents it
      until `revoke/1` or its lifetime ends it, for a simulation run's
      sender (`Testing.Simulator.Run`), which sends many requests a second.
    * `:remote` — the token also signs in a connection that does not come
      from this machine: a run whose requests load nodes send
      (`Testing.Simulator.Run`). Every other token is taken from a loopback
      connection only (`consume/2`).
    * `:ttl_ms` — token lifetime (default #{@default_ttl_ms}ms).

  Returns the opaque token string to place after `Internal ` in the
  `Proxy-Authorization` header.
  """
  @spec issue(String.t(), keyword()) :: String.t()
  def issue(tenant_id, opts \\ []) when is_binary(tenant_id) do
    GenServer.call(__MODULE__, {:issue, tenant_id, opts})
  end

  @doc "Ends a token before its lifetime does."
  @spec revoke(String.t()) :: :ok
  def revoke(token) when is_binary(token), do: GenServer.call(__MODULE__, {:revoke, token})

  @doc """
  Atomically consume a token. Returns `{:ok, payload}` exactly once for a
  valid, unexpired token, and each time for a `:reusable` one; `:error` if it's
  unknown, already spent, or expired.

  `local?` is whether the connection that presents it comes from this
  machine. One that does not gets `:error` for every token but a `:remote`
  one, and spends nothing: a token on the wrong connection is still good on
  the right one.
  """
  @spec consume(String.t(), boolean()) :: {:ok, payload()} | :error
  def consume(token, local? \\ true)

  def consume(token, local?) when is_binary(token) do
    GenServer.call(__MODULE__, {:consume, token, local? == true})
  end

  def consume(_, _), do: :error

  ## ── GenServer ──────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # Guard against a duplicate start (e.g. two parallel test runs starting this
    # GenServer concurrently): `:ets.new/2` with `:named_table` raises
    # `ArgumentError` if the table already exists. A `:private` table is owned by
    # this process and destroyed when it terminates, so a normal crash-restart
    # always finds `:undefined` here — there is no stale-table case to clean up.
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :private])
    end

    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:issue, tenant_id, opts}, _from, state) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    ttl = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    expires_at = System.monotonic_time(:millisecond) + ttl

    payload =
      %{
        tenant_id: tenant_id,
        record_exchange: Keyword.get(opts, :record_exchange, true) != false,
        redact_credentials: Keyword.get(opts, :redact_credentials, false) == true
      }
      |> put_trace(Keyword.get(opts, :trace_id))
      |> put_token_fetch(Keyword.get(opts, :token_fetch))
      |> put_environment(Keyword.fetch(opts, :environment))
      |> put_assistant_traffic(Keyword.get(opts, :assistant_traffic))
      |> put_remote(Keyword.get(opts, :remote))

    :ets.insert(@table, {token, payload, expires_at, opts[:reusable] == true})
    {:reply, token, state}
  end

  def handle_call({:revoke, token}, _from, state) do
    :ets.delete(@table, token)
    {:reply, :ok, state}
  end

  def handle_call({:consume, token, false}, from, state) do
    case :ets.lookup(@table, token) do
      [{^token, %{remote: true}, _expires_at, _reusable?}] ->
        handle_call({:consume, token, true}, from, state)

      # No log line: anyone at the door can send this header, at any rate.
      _local_only_or_unknown ->
        {:reply, :error, state}
    end
  end

  def handle_call({:consume, token, true}, _from, state) do
    result =
      case take(token) do
        [{^token, payload, expires_at, _reusable?}] ->
          if System.monotonic_time(:millisecond) <= expires_at do
            {:ok, payload}
          else
            # Expired single-use token presented — audit trail for this
            # privileged, tenant-impersonating auth path. Token value is a
            # secret and deliberately not logged.
            Logger.warning(
              "[InternalAuth] Rejected expired internal-auth token for tenant " <>
                "#{inspect(payload[:tenant_id])}"
            )

            :error
          end

        _ ->
          # Unknown or already-consumed token — a forged/replayed attempt on a
          # privileged auth path leaves a trace here.
          Logger.warning(
            "[InternalAuth] Rejected unknown or already-consumed internal-auth token"
          )

          :error
      end

    {:reply, result, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    # match_delete every row whose expiry is at or before now.
    :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp take(token) do
    case :ets.lookup(@table, token) do
      [{_token, _payload, _expires_at, true}] = reusable -> reusable
      _single_use_or_unknown -> :ets.take(@table, token)
    end
  end

  defp put_remote(payload, true), do: Map.put(payload, :remote, true)
  defp put_remote(payload, _local_only), do: payload

  defp put_trace(payload, trace_id) when is_binary(trace_id),
    do: Map.put(payload, :trace_id, trace_id)

  defp put_trace(payload, _trace_id), do: payload

  defp put_token_fetch(payload, %{profile_id: profile_id} = fetch) when is_binary(profile_id),
    do: Map.put(payload, :token_fetch, Map.take(fetch, [:profile_id, :environment_id]))

  defp put_token_fetch(payload, _token_fetch), do: payload

  defp put_environment(payload, {:ok, id}) when is_binary(id) or is_nil(id),
    do: Map.put(payload, :environment, %{id: id})

  defp put_environment(payload, _not_chosen), do: payload

  defp put_assistant_traffic(payload, true), do: Map.put(payload, :assistant_traffic, true)
  defp put_assistant_traffic(payload, _assistant_traffic), do: payload

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
