defmodule Alternera.Proxy.SiteCache do
  @moduledoc """
  Vhost + certificate-path cache for the reverse-proxy ingress
  (026-reverse-proxy-support T019; research.md R4, data-model.md §7).

  Owns two public, `read_concurrency` ETS tables:

    * `:reverse_proxy_vhosts` — SNI/Host → site resolution on the hot path.
      Rows: `{hostname, entry}` for exact hostnames and
      `{{:wildcard, suffix}, entry}` for `*.suffix` patterns, where `entry`
      is `%{site_id:, tenant_id:, upstream: %{scheme:, host:, port:} | nil,
      host_header_policy:, forward_headers:, send_traceparent:,
      send_correlation_id:, send_request_start:, send_server_timing:, cert_id:, hostname:}`;
      `upstream` is nil for an answer-only site (no upstream).
    * `:reverse_proxy_cert_keys` — `cert_id → [cert: [der], key: {type, der}]`,
      the `:ssl.handshake_continue/3` options for a site's certificate,
      decoded from the database row on first use. The key never touches
      disk. It used to be written as PEM files that every handshake
      missing the cache rewrote in place, so concurrent first handshakes
      could read a truncated file, and OTP's PEM cache (keyed by filename)
      could keep the truncated content for its two-minute re-check
      interval (divergence D-15). Handing `:ssl` DER leaves no file to
      race on and no PEM cache entry.

  Both tables are created crash-survivably OUTSIDE this GenServer
  (SettingsCache pattern): `init_tables/0` runs from
  `Alternera.Application.start/2`, and `init/1` only creates them
  defensively for standalone starts (tests). A SiteCache crash-restart
  therefore serves stale-but-usable entries instead of an empty table.

  The loader applies the three-layer gating state machine via
  `effective?/1`: installation config flag → tenant
  `reverse_proxy_enabled` → site `enabled`. Any false layer
  makes the site absent from the table (indistinguishable from never
  existed).

  Refresh: periodic (`cache_refresh_ms` in
  `config :alternera, :reverse_proxy`, default #{30_000}ms) plus
  synchronous `refresh/0` invoked from Ash write hooks
  (`Alternera.Proxy.SiteCache.RefreshChange`) so the local node
  is coherent before a write returns (contracts/reverse_sites_api.md
  "Cache-coherence contract"). A reload inserts the new rows and then
  deletes the keys that are no longer among them, so a lookup never meets
  an empty table. It then closes the established connections of every site
  that is no longer in the table (`ConnectionTracker.close_sites_not_in/2`):
  a connection is pinned to its site when it is admitted, and would
  otherwise go on being served after the site was disabled or deleted. A
  site that is still served keeps its connections, with the configuration
  they resolved when they were admitted, unless its sign-in or
  client-certificate settings changed: those connections are closed too
  (the entry's `security_policy`), so a tightened site reaches clients that
  stay connected.
  """

  use GenServer
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.HostPattern
  alias Alternera.KeptReads
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Proxy.ReverseSiteHostname
  alias Alternera.Proxy.SiteCache.Matcher
  alias Alternera.Settings.Defaults
  alias Alternera.SSL.ServerCertificate
  alias Alternera.SSL.X509

  @vhosts_table :reverse_proxy_vhosts
  @cert_keys_table :reverse_proxy_cert_keys
  @pool_sizes_table :reverse_proxy_site_pool_sizes
  @default_refresh_ms 30_000
  @refresh_call_timeout 15_000

  @typedoc "Vhost entry stored per hostname row."
  @type entry :: %{
          site_id: String.t(),
          tenant_id: String.t(),
          upstream: %{scheme: :http | :https, host: String.t(), port: pos_integer()} | nil,
          host_header_policy: :preserve | :rewrite,
          forward_headers: boolean(),
          send_traceparent: boolean(),
          send_correlation_id: boolean(),
          send_request_start: boolean(),
          send_server_timing: boolean(),
          max_concurrent_connections: pos_integer() | nil,
          upstream_pool_size: pos_integer() | nil,
          upstream_http2_connections: pos_integer() | nil,
          sign_in: :open | :optional | :required,
          accept_draft_calls: boolean(),
          api_key_header: String.t() | nil,
          client_id_header: String.t(),
          client_secret_header: String.t(),
          upstream_checks_client_secret: boolean(),
          cert_id: String.t() | nil,
          hostname: String.t(),
          security_policy: non_neg_integer()
        }

  # ────────────────────────────────────────────────────────────────────
  # Table lifecycle
  # ────────────────────────────────────────────────────────────────────

  @doc """
  Creates the vhost and cert-path ETS tables if absent.

  Called from `Alternera.Application.start/2` (before the supervision
  tree) so the tables — and the entries in them — survive restarts of this
  GenServer, and defensively from `init/1` for standalone starts.
  """
  @spec init_tables() :: :ok
  def init_tables do
    Enum.each([@vhosts_table, @cert_keys_table, @pool_sizes_table], fn table ->
      if :ets.whereis(table) == :undefined do
        :ets.new(table, [:set, :public, :named_table, {:read_concurrency, true}])
      end
    end)

    :ok
  end

  # ────────────────────────────────────────────────────────────────────
  # Client API
  # ────────────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Synchronously reloads the vhost table from the database. Serialized
  through the GenServer when it is running; falls back to an inline load
  in the caller (switch flips in tests, maintenance) when it is not.
  """
  @spec refresh() :: :ok | {:error, term()}
  def refresh do
    case Process.whereis(__MODULE__) do
      nil -> load_and_store()
      pid -> GenServer.call(pid, :refresh, @refresh_call_timeout)
    end
  end

  @doc """
  Resolves a raw SNI/Host hostname against the live vhost table, in
  `HostPattern.Index.lookup/3`'s order over the rows `vhost_rows/1` built:
  exact row first, then wildcard rows walking suffixes longest-first
  (drop one leading label at a time), so the most specific wildcard wins
  and a wildcard never matches its own apex. Normalization (downcase,
  trailing-dot strip, charlist input) via `Matcher.normalize/1`; callers
  strip the port.

  A name longer than a DNS name can be (253 bytes, 254 with the root dot) is
  `:no_match` before anything is done with it: the name is the client's
  (SNI, `Host`, `:authority`), and a 64,000-byte one made of dots cost 32
  seconds of CPU in the suffix walk.
  """
  @spec match(String.t() | charlist() | nil) :: {:ok, entry()} | :no_match
  def match(hostname) do
    with false <- longer_than_a_dns_name?(hostname),
         true <- table_exists?(@vhosts_table),
         host when is_binary(host) <- Matcher.normalize(hostname) do
      case :ets.lookup(@vhosts_table, host) do
        [{^host, entry}] -> {:ok, entry}
        [] -> wildcard_lookup(host)
      end
    else
      _ -> :no_match
    end
  end

  @max_hostname_bytes 254

  defp longer_than_a_dns_name?(hostname) when is_binary(hostname),
    do: byte_size(hostname) > @max_hostname_bytes

  # `length/1` would walk a whole charlist; this stops one past the limit.
  defp longer_than_a_dns_name?(hostname) when is_list(hostname),
    do: match?([_ | _], Enum.drop(hostname, @max_hostname_bytes))

  defp longer_than_a_dns_name?(_other), do: false

  @doc """
  The entry of `site`, whose `:hostnames` are loaded, for a request to `host`,
  as `match/1` answers it where the site is served. For a request the app sends
  itself, which needs no listener; `:no_match` when `host` is not the site's or
  the site is switched off.
  """
  @spec entry_of(ReverseSite.t(), String.t() | nil) :: {:ok, entry()} | :no_match
  def entry_of(%{enabled: false}, _host), do: :no_match

  def entry_of(site, host) do
    found =
      site.hostnames
      |> Enum.map(&{&1, &1})
      |> HostPattern.Index.build()
      |> HostPattern.Index.lookup(host)

    case found do
      [hostname | _] when is_binary(hostname) -> {:ok, build_entry(site, %{hostname: hostname})}
      _none -> :no_match
    end
  end

  @doc "The `:reverse` context of the site `entry` for a request from `client_ip` (as `ReverseProxy.Ingress` builds it)."
  @spec context(entry(), String.t(), binary() | nil) :: map()
  def context(entry, client_ip, client_certificate_der \\ nil) do
    %{
      site_id: entry.site_id,
      fixed_upstream: entry.upstream,
      host_header_policy: entry.host_header_policy,
      forward_headers: entry.forward_headers,
      send_traceparent: entry.send_traceparent,
      send_correlation_id: Map.get(entry, :send_correlation_id, false),
      send_request_start: entry.send_request_start,
      send_server_timing: entry.send_server_timing,
      sign_in: Map.get(entry, :sign_in, :open),
      sign_in_methods: Map.get(entry, :sign_in_methods, [:api_key]),
      api_key_header: Map.get(entry, :api_key_header),
      client_id_header: Map.get(entry, :client_id_header),
      client_secret_header: Map.get(entry, :client_secret_header),
      upstream_checks_client_secret: Map.get(entry, :upstream_checks_client_secret, false),
      trusted_issuer_ids: Map.get(entry, :trusted_issuer_ids, []),
      pass_token_upstream: Map.get(entry, :pass_token_upstream, false),
      rate_limit_fields: Map.get(entry, :rate_limit_fields, false),
      accept_draft_calls: Map.get(entry, :accept_draft_calls, false),
      client_certificate_der: client_certificate_der,
      client_ip: client_ip
    }
  end

  @doc """
  Is the site among the served ones? True when the table is not there to
  ask, so that a caller that drops what belongs to sites no longer served
  drops nothing then.
  """
  @spec served_site?(term()) :: boolean()
  def served_site?(site_id) do
    not table_exists?(@pool_sizes_table) or :ets.member(@pool_sizes_table, site_id)
  end

  @doc """
  The size of the HTTP/1.1 pool a site's own upstream is dialed from: the
  site's `upstream_pool_size`, or
  `Settings.Defaults.reverse_site_upstream_pool_size/0` when it sets none
  or is not in the table. Read per request (`H1PoolForwarder`,
  `H2HolderCodec`), so a saved size reaches connections that were open
  before it, as soon as the table reloads.
  """
  @spec upstream_pool_size(String.t()) :: pos_integer()
  def upstream_pool_size(site_id) when is_binary(site_id) do
    with true <- table_exists?(@pool_sizes_table),
         [{^site_id, size, _http2}] <- :ets.lookup(@pool_sizes_table, site_id) do
      size
    else
      _ -> Defaults.reverse_site_upstream_pool_size()
    end
  end

  @doc """
  The `H1ConnectionPool.acquire/5` options that put a dial to a site's own
  upstream in the site's pool, at its current size. The one place both
  doors (`H1PoolForwarder`, and `H2ToH1Translator` for bridged HTTP/2)
  derive them, so a site's clients share one pool whichever protocol they
  speak. `H2ConnectionHolder` reads `upstream_http2_connections/1` itself.
  """
  @spec upstream_pool_opts(String.t()) :: keyword()
  def upstream_pool_opts(site_id) when is_binary(site_id),
    do: [reverse_site_id: site_id, size: upstream_pool_size(site_id)]

  @doc """
  The most HTTP/2 connections a site's own upstream may have: the site's
  `upstream_http2_connections`, or nil when it sets none (or is not in the
  table), for the tenant's `http2_max_connections_per_host`. Read per
  acquire by `H2ConnectionHolder`, so a saved limit applies to the next one.
  """
  @spec upstream_http2_connections(String.t()) :: pos_integer() | nil
  def upstream_http2_connections(site_id) when is_binary(site_id) do
    with true <- table_exists?(@pool_sizes_table),
         [{^site_id, _size, http2}] <- :ets.lookup(@pool_sizes_table, site_id) do
      http2
    else
      _ -> nil
    end
  end

  @doc """
  The exact hostnames the tenant `tenant_id` is served under, each with its
  entry, sorted by hostname. Wildcard rows are left out: they name no one
  host.
  """
  @spec exact_hosts(String.t()) :: [{String.t(), entry()}]
  def exact_hosts(tenant_id) do
    if table_exists?(@vhosts_table) do
      @vhosts_table
      |> :ets.match_object({:_, %{tenant_id: tenant_id}})
      |> Enum.filter(fn {host, _entry} -> is_binary(host) end)
      |> Enum.sort_by(&elem(&1, 0))
    else
      []
    end
  end

  @doc """
  The three-layer gating state machine: a site is served iff installation
  flag AND tenant switch AND site switch are all true.
  """
  @spec effective?(%{
          installation_enabled: boolean(),
          tenant_enabled: boolean(),
          site_enabled: boolean()
        }) :: boolean()
  def effective?(%{
        installation_enabled: installation_enabled,
        tenant_enabled: tenant_enabled,
        site_enabled: site_enabled
      }) do
    installation_enabled == true and tenant_enabled == true and site_enabled == true
  end

  @doc """
  Returns the `:ssl` options that serve a server certificate:
  `{:ok, [cert: [leaf_der | chain_ders], key: {key_type, key_der}]}`.
  Decoded from the database row (key decrypted through the Vault) on first
  use and cached in `:reverse_proxy_cert_keys`; key material is never
  logged and never written to disk.

  Concurrent misses for the same certificate each decode it and insert the
  same value; nothing is shared between them but the ETS row, so no
  caller can observe a partial result.

  `tenant_id` scopes the DB read (`ServerCertificate` uses attribute
  multitenancy) — pass it when known (the vhost entry carries it); with
  `nil` the tenant is resolved by scanning the vhost table for a site
  referencing this certificate.
  """
  @spec cert_options(String.t() | nil, String.t() | nil) ::
          {:ok, keyword()} | {:error, term()}
  def cert_options(cert_id, tenant_id \\ nil)

  def cert_options(nil, _tenant_id), do: {:error, :no_certificate}

  def cert_options(cert_id, tenant_id) when is_binary(cert_id) do
    case cached_cert_options(cert_id) do
      {:ok, options} -> {:ok, options}
      :miss -> load_cert_options(cert_id, tenant_id)
    end
  end

  @doc """
  Drops the cached `:ssl` options for `cert_id` (certificate
  update/destroy invalidation); the next handshake decodes the row again.
  """
  @spec invalidate_cert(String.t()) :: :ok
  def invalidate_cert(cert_id) when is_binary(cert_id) do
    if table_exists?(@cert_keys_table), do: :ets.delete(@cert_keys_table, cert_id)
    :ok
  end

  # ────────────────────────────────────────────────────────────────────
  # GenServer callbacks
  # ────────────────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # In the application tree the tables already exist (init_tables/0 from
    # Application.start, so entries survive a restart of this process).
    # Create them here only for standalone starts (tests).
    init_tables()
    remove_legacy_cert_files()

    # Sites created before this supervisor started must be visible the
    # moment start_link returns (listener contract), so load synchronously.
    case load_and_store() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Proxy.SiteCache] Initial site load failed (serving stale/empty table): #{inspect(reason)}"
        )
    end

    schedule_refresh()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    {:reply, load_and_store(), state}
  end

  @impl true
  def handle_info(:refresh, state) do
    case load_and_store() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Proxy.SiteCache] Periodic refresh failed (keeping previous entries): #{inspect(reason)}"
        )
    end

    schedule_refresh()
    {:noreply, state}
  end

  # ────────────────────────────────────────────────────────────────────
  # Loader
  # ────────────────────────────────────────────────────────────────────

  defp load_and_store do
    case load_rows() do
      {:ok, rows} ->
        store_rows(rows)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp store_rows(rows) do
    if table_exists?(@vhosts_table) do
      # The new rows go in first and the keys that are no longer among them
      # are deleted after, so a lookup never meets an empty table.
      :ets.insert(@vhosts_table, rows)
      current = MapSet.new(rows, fn {key, _entry} -> key end)

      for {key, _entry} <- :ets.tab2list(@vhosts_table), not MapSet.member?(current, key) do
        :ets.delete(@vhosts_table, key)
      end

      store_pool_sizes(rows)

      close_unserved_connections(rows)
      keep_certificates(rows)
      :ok
    else
      Logger.error(
        "[Proxy.SiteCache] Vhost table #{inspect(@vhosts_table)} missing; init_tables/0 was never run"
      )

      {:error, :vhosts_table_missing}
    end
  end

  # What the sites are served with, for a start without the database: one is
  # otherwise read at the first connection to its site. A certificate's row
  # does not change but for its name.
  defp keep_certificates(rows) do
    served =
      for {_host, %{cert_id: id, tenant_id: tenant}} when id != nil <- rows, do: {tenant, id}

    served = Enum.group_by(served, &elem(&1, 0), &[elem(&1, 1)])

    for {tenant_id, ids} <- served do
      for [id] <- Enum.uniq(ids),
          do:
            KeptReads.have({:server_certificate, tenant_id, id}, fn ->
              load_certificate(id, tenant_id)
            end)

      KeptReads.retain(:server_certificate, tenant_id, ids)
    end
  end

  # One row per served site: its HTTP/1.1 pool size resolved, and its HTTP/2
  # connection limit or nil. Written the same way as
  # the vhost rows, new before stale, so a lookup never finds the table empty.
  defp store_pool_sizes(rows) do
    if table_exists?(@pool_sizes_table) do
      sizes =
        rows
        |> Enum.map(fn {_key, entry} ->
          {entry.site_id, resolved_pool_size(entry), http2_connections(entry)}
        end)
        |> Enum.uniq()

      :ets.insert(@pool_sizes_table, sizes)
      current = MapSet.new(sizes, &elem(&1, 0))

      # By key alone, whatever a row's shape, so a row an earlier version
      # of this module wrote is removed too.
      for row <- :ets.tab2list(@pool_sizes_table),
          not MapSet.member?(current, elem(row, 0)) do
        :ets.delete(@pool_sizes_table, elem(row, 0))
      end
    end

    :ok
  end

  defp resolved_pool_size(%{upstream_pool_size: size}) when is_integer(size) and size > 0,
    do: size

  defp resolved_pool_size(_entry), do: Defaults.reverse_site_upstream_pool_size()

  # nil: the holder takes the tenant's `http2_max_connections_per_host`.
  defp http2_connections(%{upstream_http2_connections: n}) when is_integer(n) and n > 0, do: n
  defp http2_connections(_entry), do: nil

  # A connection is pinned to its site when the ingress admits it, and a
  # WebSocket or an idle keep-alive connection asks nothing of this table
  # again. A site that has left the table (disabled, deleted, or absent
  # because a gating layer went off), or whose security policy changed
  # since a connection was admitted, therefore has those connections closed
  # here, on every reload: the one a write on this node triggers, and the
  # periodic one that brings in a write made on another node.
  defp close_unserved_connections(rows) do
    served = for {_key, entry} <- rows, do: {entry.site_id, entry.security_policy}
    _closed = ConnectionTracker.close_sites_not_in(served)
    :ok
  end

  defp load_rows do
    installation_enabled = installation_enabled?()

    if installation_enabled do
      load_rows_from_db(installation_enabled)
    else
      # Layer 1 off ⇒ every site is absent; skip the DB entirely.
      {:ok, []}
    end
  rescue
    error ->
      Logger.error("[Proxy.SiteCache] Site load failed: #{Exception.message(error)}")

      {:error, error}
  end

  defp load_rows_from_db(installation_enabled),
    do: KeptReads.read({:sites}, fn -> read_rows(installation_enabled) end)

  defp read_rows(installation_enabled) do
    tenant_enabled_by_id =
      Tenant
      |> Ash.read!(authorize?: false)
      |> Map.new(fn tenant ->
        # A disabled tenant's sites are absent like any other failed gate
        # layer: unknown SNI/Host, no cert served, 421 on the plain listener.
        {tenant.id, tenant.reverse_proxy_enabled == true and tenant.disabled != true}
      end)

    # ReverseSiteHostname is deliberately non-multitenant (global hostname
    # uniqueness), so one read yields every tenant's rows.
    hostname_rows = Ash.read!(ReverseSiteHostname, authorize?: false)

    sites_by_id =
      hostname_rows
      |> Enum.map(& &1.tenant_id)
      |> Enum.uniq()
      |> Enum.filter(&Map.get(tenant_enabled_by_id, &1, false))
      |> Enum.flat_map(fn tenant_id ->
        Ash.read!(ReverseSite, authorize?: false, tenant: tenant_id)
      end)
      |> Map.new(fn site -> {site.id, site} end)

    entries =
      for row <- hostname_rows,
          site = Map.get(sites_by_id, row.reverse_site_id),
          site != nil,
          effective?(%{
            installation_enabled: installation_enabled,
            tenant_enabled: Map.get(tenant_enabled_by_id, row.tenant_id, false),
            site_enabled: site.enabled
          }) do
        {row.hostname, build_entry(site, row)}
      end

    {:ok, vhost_rows(entries)}
  end

  @doc false
  # `{hostname, entry}` pairs → table rows, through `HostPattern.Index`:
  # its exact tier becomes `{hostname, entry}` rows and its suffix tier
  # `{{:wildcard, suffix}, entry}` rows, so the table holds the two keyed
  # maps of an index and `match/1` walks them in the index's order.
  # Hostnames are unique across the installation, so each key holds one
  # entry. `HostnameSyntax` admits only exact names and `*.suffix`
  # wildcards; a stored row that reads as anything else is logged and left
  # out.
  @spec vhost_rows([{String.t(), entry()}]) :: [{String.t() | {:wildcard, String.t()}, entry()}]
  def vhost_rows(entries) do
    index = HostPattern.Index.build(entries)

    for {tier, values} <- [patterns: index.patterns, any: index.any], value <- values do
      Logger.warning(
        "[Proxy.SiteCache] Hostname #{inspect(entry_hostname(value))} is a " <>
          "#{tier} pattern, not a hostname or *.suffix; site #{inspect(entry_site(value))} " <>
          "is not served under it"
      )
    end

    exact = for {host, [{_port, entry} | _]} <- index.exact, do: {host, entry}
    suffix = for {suffix, [{_port, entry} | _]} <- index.suffix, do: {{:wildcard, suffix}, entry}
    exact ++ suffix
  end

  defp entry_hostname({_regex, _port, %{hostname: hostname}}), do: hostname
  defp entry_hostname(%{hostname: hostname}), do: hostname
  defp entry_site({_regex, _port, %{site_id: site_id}}), do: site_id
  defp entry_site(%{site_id: site_id}), do: site_id

  defp build_entry(site, hostname_row) do
    %{
      site_id: site.id,
      tenant_id: site.tenant_id,
      upstream: entry_upstream(site),
      host_header_policy: site.host_header_policy,
      forward_headers: site.forward_headers,
      send_traceparent: site.send_traceparent,
      send_correlation_id: site.send_correlation_id,
      send_request_start: site.send_request_start,
      send_server_timing: site.send_server_timing,
      # The site's own connection cap, nil for none. `Ingress` reads it when
      # it admits a connection, so an edit applies to the next connection.
      max_concurrent_connections: site.max_concurrent_connections,
      # The size of the site's own upstream pool, nil for the default;
      # resolved into the pool-size table (`upstream_pool_size/1`), which
      # the codecs read per request.
      upstream_pool_size: site.upstream_pool_size,
      # The most HTTP/2 connections to the site's own upstream, nil for the
      # tenant's; read per acquire through `upstream_http2_connections/1`.
      upstream_http2_connections: site.upstream_http2_connections,
      # Read per request by `Proxy.ReverseSignIn`, through the codec's
      # `reverse` context; `sign_in_methods` also by the TLS listener, which
      # asks for a client certificate when it names `:client_certificate`.
      sign_in: site.sign_in,
      sign_in_methods: site.sign_in_methods,
      api_key_header: site.api_key_header,
      client_id_header: site.client_id_header,
      client_secret_header: site.client_secret_header,
      upstream_checks_client_secret: site.upstream_checks_client_secret,
      trusted_issuer_ids: site.trusted_issuer_ids,
      pass_token_upstream: site.pass_token_upstream,
      rate_limit_fields: site.rate_limit_fields,
      # Whether the site takes the `Alternera-Draft` header (`DraftCall`).
      accept_draft_calls: site.accept_draft_calls,
      cert_id: site.server_certificate_id,
      # What the TLS listener asks a client for (`:off`, `:optional`,
      # `:required`) and the CA certificates, as DER, it verifies one
      # against. Decoded here once per refresh, not per handshake.
      client_certificate: site.client_certificate,
      client_cas: client_cas(site),
      # The site's own client key exchange setting, nil to follow the
      # tenant; read per handshake by `KeyExchangePolicy.site_mode/3`.
      key_exchange_client: site.key_exchange_client,
      key_exchange_client_report_only: site.key_exchange_client_report_only,
      hostname: hostname_row.hostname
    }
    |> put_security_policy()
  end

  # A connection resolves the sign-in and client-certificate settings once,
  # when it is admitted (`Ingress.dispatch/7` copies them into the codec's
  # `reverse` context, and the client certificate is asked for in the
  # handshake). The hash of those settings tags the connection
  # (`ConnectionTracker.set_site/3`), and a reload that finds a different
  # hash closes it (`close_unserved_connections/1`), so tightening a site
  # reaches clients that stay connected.
  defp put_security_policy(entry) do
    policy =
      :erlang.phash2(
        {entry.sign_in, entry.sign_in_methods, entry.api_key_header, entry.trusted_issuer_ids,
         entry.client_id_header, entry.client_secret_header, entry.upstream_checks_client_secret,
         entry.pass_token_upstream, entry.client_certificate, entry.client_cas,
         entry.accept_draft_calls}
      )

    Map.put(entry, :security_policy, policy)
  end

  defp client_cas(%{client_certificate: :off}), do: []
  defp client_cas(%{client_ca_pem: pem}) when is_binary(pem), do: X509.certificate_ders(pem)
  defp client_cas(_site), do: []

  # An answer-only site has no upstream: its three columns are all nil (the
  # resource holds them all-or-none).
  defp entry_upstream(%{upstream_host: nil}), do: nil

  defp entry_upstream(site) do
    %{scheme: site.upstream_scheme, host: site.upstream_host, port: site.upstream_port}
  end

  @doc """
  Whether the reverse-proxy ingress is switched on for this installation
  (`config :alternera, :reverse_proxy, enabled:`) — gating layer 1.

  Public because the UI gates reverse-proxy-specific affordances (the
  monitor's direction column and filter) on the same flag, and both must
  read it from one place: a listener that never starts can never produce
  inbound traffic, so those controls would otherwise be permanent dead
  weight on every forward-only installation.

  Read through `Alternera.ScopedEnv`, so a test can switch the flag for its
  own processes; everywhere else it is `Application.get_env/3`.
  """
  @spec installation_enabled?() :: boolean()
  def installation_enabled? do
    :reverse_proxy
    |> Alternera.ScopedEnv.get([])
    |> Keyword.get(:enabled, false) == true
  end

  defp schedule_refresh do
    Process.send_after(self(), :refresh, refresh_interval())
  end

  defp refresh_interval do
    :alternera
    |> Application.get_env(:reverse_proxy, [])
    |> Keyword.get(:cache_refresh_ms, @default_refresh_ms)
  end

  # ────────────────────────────────────────────────────────────────────
  # Wildcard lookup against the live table
  # ────────────────────────────────────────────────────────────────────

  # Walks suffixes of the (normalized) host by stripping one leading label
  # at a time, so the FIRST wildcard row found is the longest suffix — and
  # the apex itself is never tried (a wildcard never matches its apex).
  # Each suffix is a sub-binary of the host (no join, no copy), so the walk
  # is linear in the host's length.
  defp wildcard_lookup(host) do
    case :binary.split(host, ".") do
      [_single_label] ->
        :no_match

      [_first, suffix] ->
        case :ets.lookup(@vhosts_table, {:wildcard, suffix}) do
          [{{:wildcard, ^suffix}, entry}] -> {:ok, entry}
          [] -> wildcard_lookup(suffix)
        end
    end
  end

  # ────────────────────────────────────────────────────────────────────
  # Certificate options (DER, never on disk)
  # ────────────────────────────────────────────────────────────────────

  defp cached_cert_options(cert_id) do
    if table_exists?(@cert_keys_table) do
      case :ets.lookup(@cert_keys_table, cert_id) do
        [{^cert_id, options}] -> {:ok, options}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp load_cert_options(cert_id, tenant_id) do
    with {:ok, tenant_id} <- resolve_cert_tenant(cert_id, tenant_id),
         {:ok, certificate} <- load_certificate(cert_id, tenant_id),
         {:ok, key_pem} <- decrypt_key(certificate),
         {:ok, options} <- decode_cert_options(certificate, key_pem) do
      if table_exists?(@cert_keys_table), do: :ets.insert(@cert_keys_table, {cert_id, options})
      {:ok, options}
    end
  end

  defp resolve_cert_tenant(_cert_id, tenant_id) when is_binary(tenant_id), do: {:ok, tenant_id}

  defp resolve_cert_tenant(cert_id, nil) do
    with true <- table_exists?(@vhosts_table),
         %{tenant_id: tenant_id} <-
           Enum.find_value(:ets.tab2list(@vhosts_table), fn
             {_key, %{cert_id: ^cert_id} = entry} -> entry
             _other -> nil
           end) do
      {:ok, tenant_id}
    else
      _ ->
        Logger.error(
          "[Proxy.SiteCache] Cannot load certificate #{cert_id}: no tenant given and no vhost entry references it"
        )

        {:error, :unknown_certificate_tenant}
    end
  end

  defp load_certificate(cert_id, tenant_id) do
    read = fn -> Ash.get(ServerCertificate, cert_id, authorize?: false, tenant: tenant_id) end

    case KeptReads.read({:server_certificate, tenant_id, cert_id}, read) do
      {:ok, certificate} ->
        {:ok, certificate}

      {:error, error} ->
        Logger.error(
          "[Proxy.SiteCache] Failed to load server certificate #{cert_id} (tenant #{tenant_id}): #{inspect(error)}"
        )

        {:error, :certificate_not_found}
    end
  end

  defp decrypt_key(certificate) do
    case Alternera.Vault.safe_decrypt(certificate.key_pem_encrypted) do
      {:ok, key_pem} ->
        {:ok, key_pem}

      {:error, reason} ->
        # NEVER log key material — reason is an atom/struct from Vault.
        Logger.error(
          "[Proxy.SiteCache] Failed to decrypt private key for server certificate #{certificate.id}: #{inspect(reason)}"
        )

        {:error, :key_decrypt_failed}
    end
  end

  # Leaf first, then the chain, as `:ssl`'s `cert` option takes a list.
  # The key's PEM type (`RSAPrivateKey`, `ECPrivateKey`, `PrivateKeyInfo`)
  # is the `{type, der}` tag the `key` option expects.
  defp decode_cert_options(certificate, key_pem) do
    cert_ders =
      X509.certificate_ders(certificate.cert_pem) ++
        X509.certificate_ders(certificate.chain_pem || "")

    case {cert_ders, X509.find_entry(key_pem, X509.private_key_entry_types())} do
      {[_leaf | _], {:ok, {key_type, key_der, :not_encrypted}}} ->
        {:ok, [cert: cert_ders, key: {key_type, key_der}]}

      {[], _key} ->
        Logger.error(
          "[Proxy.SiteCache] Server certificate #{certificate.id} has no certificate in its cert_pem"
        )

        {:error, :certificate_unreadable}

      {_certs, _key} ->
        # NEVER log key material — only the failure class.
        Logger.error(
          "[Proxy.SiteCache] Server certificate #{certificate.id} has no usable unencrypted private key"
        )

        {:error, :key_unreadable}
    end
  end

  # Before D-15 the certificate and key were written as PEM files under
  # `ssl_certs_dir/reverse` and handed to `:ssl` by path. Nothing reads
  # them now; remove what an earlier version left behind so no private key
  # lingers on disk.
  defp remove_legacy_cert_files do
    storage_paths = Application.get_env(:alternera, :storage_paths, [])
    dir = Path.join(storage_paths[:ssl_certs_dir] || "priv/ssl/certs", "reverse")

    case File.rm_rf(dir) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        Logger.warning(
          "[Proxy.SiteCache] Failed to remove legacy certificate file #{path}: #{inspect(reason)}"
        )
    end
  end

  defp table_exists?(table), do: :ets.whereis(table) != :undefined
end
