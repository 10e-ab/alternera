defmodule AlterneraProxy.SSL.ProxyClientCertStore do
  @moduledoc """
  Per-node ETS cache of registered inbound client certificates
  (feature 029; contracts/listener_behavior.md §2, §4; research R4).

  The secure-ingress accept path calls `match/1` after every TLS handshake
  that presented a client certificate — it must be a pure ETS read: no DB.
  All loading happens at REFRESH time:

    * `refresh/0` is a FULL reload that runs IN THE CALLING PROCESS and
      writes ETS directly. The resource write-hook
      (`Changes.RefreshProxyClientCertStore`) calls it after commit, which
      makes cache coherence synchronous on the writing node (FR-011) and —
      like `ClientIdentityStore.refresh_tenant/1`, deliberately unlike
      `Proxy.SiteCache.refresh/0` — visible under the test sandbox,
      because the DB read happens on the writer's own connection.
      Full-table (not per-tenant) because the lookup key is a fingerprint
      with GLOBAL uniqueness and registration cardinality is small.
    * The GenServer only OWNS the table and runs the periodic reload that
      covers other nodes and drift (`:disabled` in test config).

  Unlike the 028 store there is no key material here (public certs only),
  so there is no poisoning machinery. Fail-closed still applies at the
  CALLER: any `{:error, _}` from `match/1` refuses the connection —
  including `:unknown` when the table is missing.

  Validity and active flags are evaluated AT MATCH TIME against the cached
  entry, so a registration expiring needs no reload to start refusing.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Accounts.SignInMethods
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.X509

  @table :proxy_client_cert_store
  @default_refresh_interval_ms 30_000

  @typedoc """
  Match-ready registration entry, as cached (keyed by fingerprint). Carries
  the proxy user's per-user version pins so the accept path never needs a
  DB read (handler processes run outside any test sandbox, and the hot
  path must stay ETS-only).
  """
  @type entry :: %{
          proxy_user_id: binary() | nil,
          tenant_id: binary(),
          display_name: binary() | nil,
          cert_active: boolean(),
          proxy_user_active: boolean(),
          auth_methods: [atom()],
          auth_match: :any | :all,
          all_reverse_sites: boolean(),
          reverse_site_ids: [binary()],
          valid_from: DateTime.t(),
          valid_until: DateTime.t(),
          compiled_pipelines_version: integer() | nil,
          mock_version: integer() | nil,
          spy_version: integer() | nil
        }

  @type match_error ::
          :unknown
          | :unassigned
          | :inactive
          | :expired
          | :not_yet_valid
          | :user_inactive
          | :method_not_enabled

  ## ── public API ─────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Resolve a presented client certificate (DER) to its registration.

  Pure ETS read; flag and validity evaluation happen here, at match time.
  Every `{:error, _}` outcome MUST refuse the connection (FR-009) — the
  reasons only differentiate the log line and error surface.
  """
  @spec match(binary()) :: {:ok, entry()} | {:error, match_error()}
  def match(peer_der) when is_binary(peer_der) do
    fingerprint = X509.fingerprint(peer_der)

    case :ets.lookup(@table, fingerprint) do
      [] ->
        {:error, :unknown}

      [{^fingerprint, entry}] ->
        evaluate(entry)
    end
  rescue
    # Table missing (store not started). A presented cert that cannot be
    # checked must fail closed, loudly — silently accepting would defeat
    # the auth method; silently :unknown forever would be undebuggable.
    ArgumentError ->
      Logger.error("[ProxyClientCertStore] ETS table missing — is the store supervised?")
      {:error, :unknown}
  end

  @doc """
  Resolve a client certificate presented at reverse site `site_id`
  (`Proxy.ReverseSignIn`). As `match/1`, but without the method check:
  the reverse door asks whether the proxy user may sign in at the site
  (`all_reverse_sites`, `reverse_site_ids`), `:site_not_allowed` when not,
  and `ReverseSignIn` then whether the user signs in with a certificate
  (`Accounts.SignInMethods`).
  """
  @spec match_at_reverse_site(binary(), binary()) ::
          {:ok, entry()} | {:error, match_error() | :site_not_allowed}
  def match_at_reverse_site(peer_der, site_id) when is_binary(peer_der) do
    fingerprint = X509.fingerprint(peer_der)

    case :ets.lookup(@table, fingerprint) do
      [] ->
        {:error, :unknown}

      [{^fingerprint, entry}] ->
        with {:ok, entry} <- evaluate(%{entry | auth_methods: [:client_cert]}) do
          if Map.get(entry, :all_reverse_sites) == true or
               site_id in Map.get(entry, :reverse_site_ids, []),
             do: {:ok, entry},
             else: {:error, :site_not_allowed}
        end
    end
  rescue
    ArgumentError ->
      Logger.error("[ProxyClientCertStore] ETS table missing — is the store supervised?")
      {:error, :unknown}
  end

  @doc """
  Full reload of all registrations (all tenants) from the DB into ETS.

  The DB read runs in the calling process on purpose (see moduledoc); only
  the ETS mutation is handed to the owner, which serializes concurrent
  refreshes. Always returns `:ok`; a failed load keeps the existing cache (a
  broken DB must not tear down a working auth table) and logs the error.
  """
  @spec refresh() :: :ok
  def refresh do
    case read_snapshot() do
      {:ok, snapshot} -> apply_snapshot(snapshot)
      :error -> :ok
    end
  end

  # A refresh's data, tagged with the moment its DB read STARTED. Two things
  # depend on that ordering, and both used to be wrong:
  #
  #   * `before_keys` is snapshotted BEFORE the read, so only fingerprints
  #     that already existed when we started looking may be pruned. The old
  #     code snapshotted the live table AFTER its own read and treated
  #     anything it did not know about as stale — so a refresh triggered by
  #     an unrelated write would delete a certificate another admin had just
  #     registered, leaving it unusable until the next periodic reload.
  #
  #   * `epoch` lets the owner drop a snapshot whose read began before one it
  #     has already applied. Without it, a slow refresh could re-insert a
  #     registration that a newer refresh had just removed for being
  #     deactivated — the fail-OPEN direction, where a revoked certificate
  #     keeps authenticating.
  defp read_snapshot do
    epoch = :erlang.unique_integer([:monotonic])
    before_keys = existing_keys()

    case load_entries() do
      {:ok, entries} ->
        {:ok, %{epoch: epoch, entries: entries, before_keys: before_keys}}

      {:error, reason} ->
        Logger.error("[ProxyClientCertStore] refresh failed: #{inspect(reason)}")
        :error
    end
  rescue
    # A RAISE gets the same treatment as `{:error, _}`: keep the table, log,
    # carry on. Without this the promise above ("a broken DB must not tear
    # down a working auth table") held only for loads that RETURN an error —
    # anything that throws went straight through `refresh/0` and killed the
    # owner. That is not hypothetical: `init/1` re-runs this load via
    # `handle_continue`, so one repeatable raise became a restart loop that
    # exhausted the supervisor's restart intensity and took the whole
    # application down with it (observed 2026-09-12: a dev hot-recompile
    # purged `ProxyUser` mid-reload, `Ash.Query.load(:proxy_user)` raised
    # ArgumentError, four crashes landed in 35ms, app exited).
    exception ->
      Logger.error(
        "[ProxyClientCertStore] refresh raised — keeping the previously loaded table: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      :error
  end

  defp existing_keys do
    :ets.select(@table, [{{:"$1", :_}, [], [:"$1"]}])
  rescue
    ArgumentError ->
      Logger.error("[ProxyClientCertStore] ETS table missing — is the store supervised?")
      []
  end

  # Serialized through the owner so the insert/prune pair of two concurrent
  # refreshes cannot interleave. The DB read has already happened in the
  # caller (sandbox visibility, see the moduledoc), so this call only ever
  # does ETS work — it never blocks on the database.
  defp apply_snapshot(snapshot) do
    case Process.whereis(__MODULE__) do
      nil ->
        Logger.error(
          "[ProxyClientCertStore] store not running — refresh discarded; " <>
            "cert-authenticated connections will use the last loaded table"
        )

        :ok

      owner ->
        GenServer.call(owner, {:apply_snapshot, snapshot}, 15_000)
    end
  catch
    :exit, reason ->
      Logger.error("[ProxyClientCertStore] could not apply refresh: #{inspect(reason)}")
      :ok
  end

  ## ── GenServer (table owner + periodic reload) ──────────────────────

  @impl true
  def init(_opts) do
    _ =
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    interval = refresh_interval_ms()

    if is_integer(interval), do: Process.send_after(self(), :reload, interval)

    # Boot load via handle_continue — same incident-driven design as
    # ClientIdentityStore (empty table between boot and the first periodic
    # tick would refuse every cert-authenticated connection for up to one
    # interval). The continue runs after init returns, so the supervisor
    # is never blocked on the DB.
    {:ok, %{interval: interval, applied_epoch: nil}, {:continue, :initial_load}}
  end

  @impl true
  def handle_continue(:initial_load, %{interval: interval} = state) do
    # Gated exactly like the periodic timer: with the reload :disabled
    # (test env) there is no sandbox owner at app boot, and tests refresh
    # their own data through the write hooks.
    state = if is_integer(interval), do: reload_inline(state), else: state
    {:noreply, state}
  end

  @impl true
  def handle_info(:reload, %{interval: interval} = state) do
    state = reload_inline(state)
    if is_integer(interval), do: Process.send_after(self(), :reload, interval)
    {:noreply, state}
  end

  @impl true
  def handle_call({:apply_snapshot, snapshot}, _from, state) do
    {:reply, :ok, apply_snapshot_to_table(state, snapshot)}
  end

  # The owner's OWN refresh runs read-then-apply inline rather than through
  # `refresh/0`: that would be a `GenServer.call` to self, i.e. a deadlock.
  # Being the serialization point, applying directly here is equivalent.
  defp reload_inline(state) do
    case read_snapshot() do
      {:ok, snapshot} -> apply_snapshot_to_table(state, snapshot)
      :error -> state
    end
  end

  defp apply_snapshot_to_table(state, %{
         epoch: epoch,
         entries: entries,
         before_keys: before_keys
       }) do
    if stale_snapshot?(state.applied_epoch, epoch) do
      # A refresh whose read began LATER has already landed; ours carries
      # older rows and must not overwrite it.
      state
    else
      new_keys = MapSet.new(entries, fn {fingerprint, _} -> fingerprint end)

      :ets.insert(@table, entries)

      before_keys
      |> Enum.reject(&MapSet.member?(new_keys, &1))
      |> Enum.each(&:ets.delete(@table, &1))

      %{state | applied_epoch: epoch}
    end
  rescue
    ArgumentError ->
      Logger.error("[ProxyClientCertStore] ETS table missing — is the store supervised?")
      state
  end

  defp stale_snapshot?(nil, _epoch), do: false
  defp stale_snapshot?(applied_epoch, epoch), do: epoch <= applied_epoch

  ## ── evaluation ─────────────────────────────────────────────────────

  defp evaluate(entry) do
    now = DateTime.utc_now()

    cond do
      entry.cert_active != true ->
        {:error, :inactive}

      # Registered but not yet bound to a proxy user: there is no identity to
      # authenticate AS. Distinguished from :user_inactive so the log says
      # "finish assigning this certificate", not "this user is disabled".
      entry.proxy_user_id == nil ->
        {:error, :unassigned}

      entry.proxy_user_active != true ->
        {:error, :user_inactive}

      # Unified auth model: a registration only participates in handshake
      # matching while its user has the :client_cert method selected —
      # otherwise the cert is refused like any unrecognized one (contract
      # §3 second amendment; the reason only sharpens the log line).
      :client_cert not in entry.auth_methods ->
        {:error, :method_not_enabled}

      DateTime.compare(now, entry.valid_from) == :lt ->
        {:error, :not_yet_valid}

      DateTime.compare(now, entry.valid_until) == :gt ->
        {:error, :expired}

      true ->
        {:ok, entry}
    end
  end

  ## ── loading ────────────────────────────────────────────────────────

  # Test seam, read from the same Application env key as `refresh_interval_ms`
  # above: a 0-arity function returning `{:ok, entries} | {:error, reason}`, or
  # raising. It exists because the containment guarantee in `read_snapshot/0`
  # is about EXCEPTIONS, and there is no honest way to make the real Ash read
  # throw from a test — the sandbox hands every process a connection, and the
  # production trigger (a hot recompile purging `ProxyUser`) cannot be staged
  # in-process without killing the suite the same way it killed the app.
  defp load_entries do
    case Application.get_env(:alternera_proxy, __MODULE__, [])[:loader] do
      nil -> load_entries_from_db()
      loader when is_function(loader, 0) -> loader.()
    end
  end

  defp load_entries_from_db do
    require Ash.Query

    # A disabled tenant's certificates are simply absent from the store, so
    # its clients refuse at the handshake like any unknown fingerprint. The
    # tenant-disable write hook (`Changes.RefreshAuthCachesOnDisabledChange`)
    # triggers a refresh so the flip doesn't wait on the periodic reload.
    ProxyClientCertificate
    |> Ash.Query.filter(tenant.disabled == false)
    |> Ash.Query.load(:proxy_user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, certs} -> {:ok, Enum.map(certs, &to_row/1)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp to_row(cert) do
    row =
      Map.merge(
        %{
          proxy_user_id: cert.proxy_user_id,
          tenant_id: cert.tenant_id,
          cert_active: cert.active,
          valid_from: cert.valid_from,
          valid_until: cert.valid_until
        },
        proxy_user_fields(cert.proxy_user)
      )

    {cert.fingerprint_sha256, row}
  end

  # The certificate's proxy user as the row carries it; a certificate whose
  # user is gone gets the fields of an inactive user with no methods.
  defp proxy_user_fields(nil) do
    %{
      display_name: nil,
      proxy_user_active: false,
      auth_methods: [],
      auth_match: :any,
      all_reverse_sites: false,
      reverse_site_ids: [],
      compiled_pipelines_version: nil,
      mock_version: nil,
      spy_version: nil
    }
  end

  defp proxy_user_fields(proxy_user) do
    %{
      display_name: proxy_user.display_name,
      proxy_user_active: proxy_user.active == true,
      auth_methods: SignInMethods.forward(proxy_user.auth_methods || []),
      auth_match: proxy_user.auth_match || :any,
      all_reverse_sites: proxy_user.all_reverse_sites == true,
      reverse_site_ids: proxy_user.reverse_site_ids || [],
      compiled_pipelines_version: proxy_user.compiled_pipelines_version,
      mock_version: proxy_user.mock_version,
      spy_version: proxy_user.spy_version
    }
  end

  defp refresh_interval_ms do
    :alternera_proxy
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:refresh_interval_ms, @default_refresh_interval_ms)
  end
end
