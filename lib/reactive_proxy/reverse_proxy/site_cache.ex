defmodule ReactiveProxy.ReverseProxy.SiteCache do
  @moduledoc """
  Vhost + certificate-path cache for the reverse-proxy ingress
  (026-reverse-proxy-support T019; research.md R4, data-model.md §7).

  Owns two public, `read_concurrency` ETS tables:

    * `:reverse_proxy_vhosts` — SNI/Host → site resolution on the hot path.
      Rows: `{hostname, entry}` for exact hostnames and
      `{{:wildcard, suffix}, entry}` for `*.suffix` patterns, where `entry`
      is `%{site_id:, tenant_id:, upstream: %{scheme:, host:, port:},
      host_header_policy:, forward_headers:, cert_id:, hostname:}`.
    * `:reverse_proxy_cert_paths` — `cert_id → {certfile, keyfile}` for
      `sni_fun` handshake options (materialized PEMs on disk).

  Both tables are created crash-survivably OUTSIDE this GenServer
  (SettingsCache pattern): `init_tables/0` runs from
  `ReactiveProxy.Application.start/2`, and `init/1` only creates them
  defensively for standalone starts (tests). A SiteCache crash-restart
  therefore serves stale-but-usable entries instead of an empty table.

  The loader applies the four-layer gating state machine (data-model.md
  "State transitions") via `effective?/1`: installation config flag →
  license (`Licensing.feature_enabled?/1`, loader-only, never on the hot
  path) → tenant `reverse_proxy_enabled` → site `enabled`. Any false layer
  makes the site absent from the table (indistinguishable from never
  existed).

  Refresh: periodic (`cache_refresh_ms` in
  `config :reactive_proxy, :reverse_proxy`, default #{30_000}ms) plus
  synchronous `refresh/0` invoked from Ash write hooks
  (`ReactiveProxy.ReverseProxy.SiteCache.RefreshChange`) so the local node
  is coherent before a write returns (contracts/reverse_sites_api.md
  "Cache-coherence contract"). A reload inserts the new rows and then
  deletes the keys that are no longer among them, so a lookup never meets
  an empty table. It then closes the established connections of every site
  that is no longer in the table (`ConnectionTracker.close_sites_not_in/2`):
  a connection is pinned to its site when it is admitted, and would
  otherwise go on being served after the site was disabled or deleted. A
  site that is still served keeps its connections, with the configuration
  they resolved when they were admitted.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.HostPattern
  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Proxy.ReverseSite
  alias ReactiveProxy.Proxy.ReverseSiteHostname
  alias ReactiveProxy.ReverseProxy.SiteCache.Matcher
  alias ReactiveProxy.SSL.ServerCertificate

  @vhosts_table :reverse_proxy_vhosts
  @cert_paths_table :reverse_proxy_cert_paths
  @default_refresh_ms 30_000
  @refresh_call_timeout 15_000

  @typedoc "Vhost entry stored per hostname row."
  @type entry :: %{
          site_id: String.t(),
          tenant_id: String.t(),
          upstream: %{scheme: :http | :https, host: String.t(), port: pos_integer()},
          host_header_policy: :preserve | :rewrite,
          forward_headers: boolean(),
          max_concurrent_connections: pos_integer() | nil,
          cert_id: String.t() | nil,
          hostname: String.t()
        }

  # ────────────────────────────────────────────────────────────────────
  # Table lifecycle
  # ────────────────────────────────────────────────────────────────────

  @doc """
  Creates the vhost and cert-path ETS tables if absent.

  Called from `ReactiveProxy.Application.start/2` (before the supervision
  tree) so the tables — and the entries in them — survive restarts of this
  GenServer, and defensively from `init/1` for standalone starts.
  """
  @spec init_tables() :: :ok
  def init_tables do
    Enum.each([@vhosts_table, @cert_paths_table], fn table ->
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
  in the caller (license flips in tests, maintenance) when it is not.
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
  """
  @spec match(String.t() | charlist() | nil) :: {:ok, entry()} | :no_match
  def match(hostname) do
    with true <- table_exists?(@vhosts_table),
         host when is_binary(host) <- Matcher.normalize(hostname) do
      case :ets.lookup(@vhosts_table, host) do
        [{^host, entry}] -> {:ok, entry}
        [] -> wildcard_lookup(host)
      end
    else
      _ -> :no_match
    end
  end

  @doc """
  The four-layer gating state machine (data-model.md "State transitions"):
  a site is served iff installation flag AND license AND tenant switch AND
  site switch are all true.
  """
  @spec effective?(%{
          installation_enabled: boolean(),
          licensed: boolean(),
          tenant_enabled: boolean(),
          site_enabled: boolean()
        }) :: boolean()
  def effective?(%{
        installation_enabled: installation_enabled,
        licensed: licensed,
        tenant_enabled: tenant_enabled,
        site_enabled: site_enabled
      }) do
    installation_enabled == true and licensed == true and
      tenant_enabled == true and site_enabled == true
  end

  @doc """
  Returns `{:ok, {certfile, keyfile}}` disk paths for a server
  certificate, materializing the PEMs under `ssl_certs_dir/reverse` on
  first use (key file mode 0600; key material never logged) and caching
  the paths in `:reverse_proxy_cert_paths`.

  `tenant_id` scopes the DB read (`ServerCertificate` uses attribute
  multitenancy) — pass it when known (the vhost entry carries it); with
  `nil` the tenant is resolved by scanning the vhost table for a site
  referencing this certificate.
  """
  @spec materialize_cert(String.t() | nil, String.t() | nil) ::
          {:ok, {Path.t(), Path.t()}} | {:error, term()}
  def materialize_cert(cert_id, tenant_id \\ nil)

  def materialize_cert(nil, _tenant_id), do: {:error, :no_certificate}

  def materialize_cert(cert_id, tenant_id) when is_binary(cert_id) do
    case cached_cert_paths(cert_id) do
      {:ok, paths} -> {:ok, paths}
      :miss -> do_materialize_cert(cert_id, tenant_id)
    end
  end

  @doc """
  Drops the cached cert paths and removes the materialized files for
  `cert_id` (certificate update/destroy invalidation).
  """
  @spec invalidate_cert(String.t()) :: :ok
  def invalidate_cert(cert_id) when is_binary(cert_id) do
    if table_exists?(@cert_paths_table), do: :ets.delete(@cert_paths_table, cert_id)

    Enum.each([cert_file_path(cert_id), key_file_path(cert_id)], fn path ->
      case File.rm(path) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[ReverseProxy.SiteCache] Failed to remove materialized cert file #{path}: #{inspect(reason)}"
          )
      end
    end)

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

    # Sites created before this supervisor started must be visible the
    # moment start_link returns (listener contract), so load synchronously.
    case load_and_store() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[ReverseProxy.SiteCache] Initial site load failed (serving stale/empty table): #{inspect(reason)}"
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
          "[ReverseProxy.SiteCache] Periodic refresh failed (keeping previous entries): #{inspect(reason)}"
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

      close_unserved_connections(rows)
      :ok
    else
      Logger.error(
        "[ReverseProxy.SiteCache] Vhost table #{inspect(@vhosts_table)} missing; init_tables/0 was never run"
      )

      {:error, :vhosts_table_missing}
    end
  end

  # A connection is pinned to its site when the ingress admits it, and a
  # WebSocket or an idle keep-alive connection asks nothing of this table
  # again. A site that has left the table (disabled, deleted, or absent
  # because a gating layer went off) therefore has its connections closed
  # here, on every reload: the one a write on this node triggers, and the
  # periodic one that brings in a write made on another node.
  defp close_unserved_connections(rows) do
    served = for {_key, entry} <- rows, do: entry.site_id
    _closed = ConnectionTracker.close_sites_not_in(served)
    :ok
  end

  defp load_rows do
    installation_enabled = installation_enabled?()
    licensed = Licensing.feature_enabled?(:reverse_proxy)

    if installation_enabled and licensed do
      load_rows_from_db(installation_enabled, licensed)
    else
      # Layers 1/2 off ⇒ every site is absent; skip the DB entirely.
      {:ok, []}
    end
  rescue
    error ->
      Logger.error("[ReverseProxy.SiteCache] Site load failed: #{Exception.message(error)}")

      {:error, error}
  end

  defp load_rows_from_db(installation_enabled, licensed) do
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
            licensed: licensed,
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
        "[ReverseProxy.SiteCache] Hostname #{inspect(entry_hostname(value))} is a " <>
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
      upstream: %{
        scheme: site.upstream_scheme,
        host: site.upstream_host,
        port: site.upstream_port
      },
      host_header_policy: site.host_header_policy,
      forward_headers: site.forward_headers,
      # The site's own connection cap, nil for none. `Ingress` reads it when
      # it admits a connection, so an edit applies to the next connection.
      max_concurrent_connections: site.max_concurrent_connections,
      cert_id: site.server_certificate_id,
      hostname: hostname_row.hostname
    }
  end

  @doc """
  Whether the reverse-proxy ingress is switched on for this installation
  (`config :reactive_proxy, :reverse_proxy, enabled:`) — gating layer 1.

  Public because the UI gates reverse-proxy-specific affordances (the
  monitor's direction column and filter) on the same flag, and both must
  read it from one place: a listener that never starts can never produce
  inbound traffic, so those controls would otherwise be permanent dead
  weight on every forward-only installation.
  """
  @spec installation_enabled?() :: boolean()
  def installation_enabled? do
    :reactive_proxy
    |> Application.get_env(:reverse_proxy, [])
    |> Keyword.get(:enabled, false) == true
  end

  defp schedule_refresh do
    Process.send_after(self(), :refresh, refresh_interval())
  end

  defp refresh_interval do
    :reactive_proxy
    |> Application.get_env(:reverse_proxy, [])
    |> Keyword.get(:cache_refresh_ms, @default_refresh_ms)
  end

  # ────────────────────────────────────────────────────────────────────
  # Wildcard lookup against the live table
  # ────────────────────────────────────────────────────────────────────

  # Walks suffixes of the (normalized) host by stripping one leading label
  # at a time, so the FIRST wildcard row found is the longest suffix — and
  # the apex itself is never tried (a wildcard never matches its apex).
  defp wildcard_lookup(host) do
    case String.split(host, ".") do
      [_single_label] -> :no_match
      [_first | rest] -> try_wildcard_suffixes(rest)
    end
  end

  defp try_wildcard_suffixes([]), do: :no_match

  defp try_wildcard_suffixes([_ | shorter] = labels) do
    suffix = Enum.join(labels, ".")

    case :ets.lookup(@vhosts_table, {:wildcard, suffix}) do
      [{{:wildcard, ^suffix}, entry}] -> {:ok, entry}
      [] -> try_wildcard_suffixes(shorter)
    end
  end

  # ────────────────────────────────────────────────────────────────────
  # Certificate materialization (CertificateManager pattern)
  # ────────────────────────────────────────────────────────────────────

  defp cached_cert_paths(cert_id) do
    if table_exists?(@cert_paths_table) do
      case :ets.lookup(@cert_paths_table, cert_id) do
        [{^cert_id, {certfile, keyfile}}] -> {:ok, {certfile, keyfile}}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp do_materialize_cert(cert_id, tenant_id) do
    with {:ok, tenant_id} <- resolve_cert_tenant(cert_id, tenant_id),
         {:ok, certificate} <- load_certificate(cert_id, tenant_id),
         {:ok, key_pem} <- decrypt_key(certificate),
         {:ok, paths} <- write_cert_files(certificate, key_pem) do
      if table_exists?(@cert_paths_table), do: :ets.insert(@cert_paths_table, {cert_id, paths})
      {:ok, paths}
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
          "[ReverseProxy.SiteCache] Cannot materialize certificate #{cert_id}: no tenant given and no vhost entry references it"
        )

        {:error, :unknown_certificate_tenant}
    end
  end

  defp load_certificate(cert_id, tenant_id) do
    case Ash.get(ServerCertificate, cert_id, authorize?: false, tenant: tenant_id) do
      {:ok, certificate} ->
        {:ok, certificate}

      {:error, error} ->
        Logger.error(
          "[ReverseProxy.SiteCache] Failed to load server certificate #{cert_id} (tenant #{tenant_id}): #{inspect(error)}"
        )

        {:error, :certificate_not_found}
    end
  end

  defp decrypt_key(certificate) do
    case ReactiveProxy.Vault.safe_decrypt(certificate.key_pem_encrypted) do
      {:ok, key_pem} ->
        {:ok, key_pem}

      {:error, reason} ->
        # NEVER log key material — reason is an atom/struct from Vault.
        Logger.error(
          "[ReverseProxy.SiteCache] Failed to decrypt private key for server certificate #{certificate.id}: #{inspect(reason)}"
        )

        {:error, :key_decrypt_failed}
    end
  end

  defp write_cert_files(certificate, key_pem) do
    certfile = cert_file_path(certificate.id)
    keyfile = key_file_path(certificate.id)

    cert_material =
      case certificate.chain_pem do
        nil -> certificate.cert_pem
        chain_pem -> String.trim_trailing(certificate.cert_pem) <> "\n" <> chain_pem
      end

    with :ok <- File.mkdir_p(reverse_certs_dir()),
         # Lock the cert directory to the owner (0700) so the private key is
         # never traversable by another local user during the brief window
         # between File.write (umask, commonly 0644) and the 0600 chmod below.
         # This path is deterministic and re-materialized on every cache load,
         # so the per-file window would otherwise recur for the process lifetime.
         :ok <- File.chmod(reverse_certs_dir(), 0o700),
         :ok <- File.write(certfile, cert_material),
         :ok <- File.write(keyfile, key_pem),
         :ok <- File.chmod(keyfile, 0o600) do
      {:ok, {certfile, keyfile}}
    else
      {:error, reason} ->
        # Don't leave a world-readable partial key behind on failure.
        File.rm(keyfile)

        Logger.error(
          "[ReverseProxy.SiteCache] Failed to materialize certificate #{certificate.id} to disk: #{inspect(reason)}"
        )

        {:error, {:materialization_failed, reason}}
    end
  end

  defp cert_file_path(cert_id), do: Path.join(reverse_certs_dir(), "#{cert_id}.cert.pem")
  defp key_file_path(cert_id), do: Path.join(reverse_certs_dir(), "#{cert_id}.key.pem")

  defp reverse_certs_dir do
    storage_paths = Application.get_env(:reactive_proxy, :storage_paths, [])
    Path.join(storage_paths[:ssl_certs_dir] || "priv/ssl/certs", "reverse")
  end

  defp table_exists?(table), do: :ets.whereis(table) != :undefined
end
