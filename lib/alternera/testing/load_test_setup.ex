defmodule Alternera.Testing.LoadTestSetup do
  @moduledoc """
  Sets up a dedicated tenant and client for load testing.
  Uses IP 127.0.0.4 for authentication to isolate load test traffic.

  Called via RPC from load_test/setup_load_test.sh and load_test/run_load_test.sh
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Conformance.Fixtures
  alias Alternera.EndpointConfig
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.ScopedEnv
  alias Alternera.Testing.PipelineProbe
  alias Alternera.Testing.PipelineProfiles

  @tenant_name "Load Test"
  @client_display_name "Load Test User"
  @api_key_name "Load Test Runner API Key"
  @load_test_ip "127.0.0.4"
  @reverse_host "load-reverse.test"

  # App env key holding the initial stream limit from before a run.
  @initial_streams_before :load_test_http2_initial_streams_before

  @all_inbound_protocols [:http1, :https1, :h2c, :h2, :ws, :wss]
  @all_outbound_protocols [:http1, :https1, :h2c, :h2]

  # Default tenant settings for reset
  @default_tenant_settings %{
    disabled: false,
    ignored_hosts: [],
    mask_headers: [],
    mask_query_params: [],
    mask_body_patterns: [],
    allow_filter_on_masked_data: false,
    redaction_enabled: false,
    redact_headers: [],
    redact_query_params: [],
    redact_body_patterns: [],
    save_large_payload_to_file_domains: [],
    ssl_skip_verification_hostnames: ["localhost"],
    allowed_inbound_protocols: @all_inbound_protocols,
    allowed_outbound_protocols: @all_outbound_protocols,
    protocol_bridging: :any,
    inbound_protocol_preference: :http1,
    outbound_protocol_preference: :http1,
    websocket_enabled: false,
    allowed_protocol_bridges: [],
    recording_mode: :record_all,
    recorded_hosts: [],
    # A pipeline profile switches it on for its body steps (PipelineProfiles).
    body_transformations_enabled: false,
    # A small-payload HTTP/2 run holds it down (hold_http2_streams/1).
    inbound_http2_max_concurrent_streams: nil
  }

  @doc """
  Ensures the load test tenant, client, and IP authorization exist.
  Returns {:ok, tenant_id} or {:error, reason}.
  """
  def ensure_setup do
    Logger.info("Setting up Load Test tenant and user...")

    with {:ok, tenant} <- ensure_tenant(),
         {:ok, client} <- ensure_client(tenant),
         {:ok, _ip} <- ensure_ip_address(client, tenant),
         {:ok, _key} <- ensure_api_key(tenant) do
      Logger.info(
        "Load Test setup complete (tenant: #{short_id(tenant.id)}, IP: #{@load_test_ip})"
      )

      {:ok, tenant.id}
    else
      {:error, reason} ->
        Logger.error("Load Test setup failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Gets the load test tenant if it exists.
  """
  def get_tenant do
    Tenant
    |> Ash.Query.filter(name: @tenant_name)
    |> Ash.read_one(authorize?: false)
  end

  @doc """
  Configures the load test tenant for a specific protocol.

  Protocol settings (allowed_inbound → allowed_outbound):
  - :http            → [:http1] → [:http1]
  - :https           → [:https1] → [:https1]
  - :http2           → all → all
  - :http1_http2     → [:http1, :https1] → all (HTTP/1 inbound → HTTP/2 outbound)
  - :http2_http1     → all → [:http1, :https1] (HTTP/2 inbound → HTTP/1 outbound)
  - :https1_https2   → [:http1, :https1] → all (HTTPS/1 inbound → HTTP/2 outbound)
  - :https2_https1   → all → [:http1, :https1] (HTTPS/2 inbound → HTTP/1 outbound)
  - :websocket       → [:http1, :https1, :ws, :wss] → [:http1, :https1]
  - :http_passthrough  → [:http1] → [:http1]
  - :https_passthrough → [:https1] → [:https1]
  """
  def configure_for_protocol(protocol)
      when protocol in [
             :http,
             :https,
             :http2,
             :http2c,
             :http1_http2,
             :http2_http1,
             :https1_https2,
             :https2_https1,
             :websocket,
             :websocket_tls,
             :http_passthrough,
             :https_passthrough
           ] do
    case get_tenant() do
      {:ok, tenant} when not is_nil(tenant) ->
        {allowed_inbound, allowed_outbound} = protocol_settings(protocol)

        Logger.info(
          "Configuring Load Test tenant for #{protocol}: inbound=#{inspect(allowed_inbound)}, outbound=#{inspect(allowed_outbound)}"
        )

        # Disable HTTP/1.1 fallback for load testing:
        # - HTTP/2 outbound protocols (:http2, :http1_http2, :https1_https2): fallback wastes
        #   resources when the server actually supports HTTP/2
        # - HTTP/1.1 outbound protocols (:http2_http1, :https2_https1): fallback is irrelevant
        #   since outbound is already HTTP/1.1, but disable to prevent stale cache edge cases
        disable_fallback =
          protocol in [
            :http2,
            :http2c,
            :http1_http2,
            :http2_http1,
            :https1_https2,
            :https2_https1
          ]

        result =
          Tenant.update(
            tenant,
            %{
              allowed_inbound_protocols: allowed_inbound,
              allowed_outbound_protocols: allowed_outbound,
              protocol_bridging: :any,
              allowed_protocol_bridges: [],
              http2_fallback_to_http1: !disable_fallback,
              outbound_protocol_preference: derive_outbound_preference(allowed_outbound),
              inbound_protocol_preference: derive_inbound_preference(allowed_inbound),
              # Phase B (feature 024): force the H2→H1 bridge via the
              # tenant-level setting. The app-env fallback is unreachable for
              # cached tenants (SettingsCache coalesces nil to :auto), so an
              # Application.put_env here would be a silent no-op.
              streaming_bridge_h2_to_h1: bridge_h2_to_h1_from_env()
            },
            authorize?: false
          )

        # Refresh the settings cache so proxy uses new settings immediately
        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            {:ok, updated_tenant}

          error ->
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Configures the proxy's initial HTTP/2 max_concurrent_streams for all connections.
  The proxy starts with this conservative value and dynamically increases via SETTINGS
  update once the upstream's actual capacity is discovered.
  """
  def configure_http2_initial_max_streams(max_streams)
      when is_integer(max_streams) and max_streams > 0 do
    Logger.info("Setting HTTP/2 initial max_concurrent_streams to #{max_streams}")

    inbound_config = Application.get_env(:alternera, :inbound, [])

    # The first change of a run remembers the installation's value, which the
    # Load Test tenant's reset puts back.
    if Application.get_env(:alternera, @initial_streams_before) == nil do
      before = Keyword.fetch(inbound_config, :http2_initial_max_concurrent_streams)
      Application.put_env(:alternera, @initial_streams_before, before)
    end

    updated_config =
      Keyword.put(inbound_config, :http2_initial_max_concurrent_streams, max_streams)

    Application.put_env(:alternera, :inbound, updated_config)

    :ok
  end

  @doc """
  Holds every HTTP/2 connection of the Load Test tenant at `max_streams`
  requests at a time: the limit a connection starts with, and the tenant's
  ceiling, which `StreamBudget` would otherwise raise it to a few seconds into
  the run. The tenant's reset puts both back.
  """
  def hold_http2_streams(max_streams) when is_integer(max_streams) and max_streams > 0 do
    with {:ok, %Tenant{} = tenant} <- get_tenant(),
         {:ok, updated_tenant} <-
           Tenant.update(tenant, %{inbound_http2_max_concurrent_streams: max_streams},
             authorize?: false
           ) do
      Alternera.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)
      configure_http2_initial_max_streams(max_streams)
    else
      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        Logger.error("Could not hold the Load Test tenant's HTTP/2 streams: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Raises the connections the proxy accepts from one address for the run: its
  clients all share the Load Test IP. The limit is the whole node's, so other
  clients have it too until the Load Test tenant's reset puts the configured
  one back.
  """
  def raise_connections_per_ip(limit) do
    Logger.info("Raising connections per address to #{limit} for the load test")
    ConnectionAdmission.raise_max_connections_per_ip(limit)
  end

  defp restore_http2_initial_max_streams do
    inbound_config = Application.get_env(:alternera, :inbound, [])

    case Application.get_env(:alternera, @initial_streams_before) do
      nil ->
        :ok

      {:ok, value} ->
        put_inbound(Keyword.put(inbound_config, :http2_initial_max_concurrent_streams, value))

      :error ->
        put_inbound(Keyword.delete(inbound_config, :http2_initial_max_concurrent_streams))
    end
  end

  defp put_inbound(config) do
    Application.put_env(:alternera, :inbound, config)
    Application.delete_env(:alternera, @initial_streams_before)
  end

  @doc """
  Resets the Load Test tenant to default settings.
  This should be called at the start of each test run to ensure a clean state.
  """
  def reset_tenant_settings do
    case get_tenant() do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.info("Resetting Load Test tenant to default settings...")

        result =
          Tenant.update(
            tenant,
            @default_tenant_settings,
            authorize?: false
          )

        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            undo_run_setup(updated_tenant)
            Logger.info("Load Test tenant reset to default settings")
            {:ok, updated_tenant}

          error ->
            Logger.error("Failed to reset tenant settings: #{inspect(error)}")
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Configures passthrough hosts for the Load Test tenant.
  Traffic to these hosts will NOT be recorded (passthrough mode).
  The hosts are added to ignored_hosts with recording_mode: :record_all.

  ## Parameters
  - hosts: List of hostnames to pass through (e.g., ["localhost:9999", "localhost:10000"])
  """
  def configure_passthrough_hosts(hosts) when is_list(hosts) do
    case get_tenant() do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.info("Configuring passthrough hosts: #{inspect(hosts)}")

        result =
          Tenant.update(
            tenant,
            %{
              ignored_hosts: hosts,
              recording_mode: :record_all
            },
            authorize?: false
          )

        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            Logger.info("Passthrough hosts configured: #{length(hosts)} hosts")
            {:ok, updated_tenant}

          error ->
            Logger.error("Failed to configure passthrough hosts: #{inspect(error)}")
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Clears all passthrough hosts from the Load Test tenant.
  Returns traffic to normal recording mode.
  """
  def clear_passthrough_hosts do
    case get_tenant() do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.info("Clearing passthrough hosts...")

        result =
          Tenant.update(
            tenant,
            %{
              ignored_hosts: [],
              recording_mode: :record_all
            },
            authorize?: false
          )

        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            Logger.info("Passthrough hosts cleared")
            {:ok, updated_tenant}

          error ->
            Logger.error("Failed to clear passthrough hosts: #{inspect(error)}")
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Generates passthrough host patterns for load testing.
  Returns ["localhost"] since the proxy strips ports before matching.

  The proxy's `should_ignore_host?` function strips the port from hosts
  (e.g., "localhost:9999" -> "localhost") before pattern matching, so we
  only need to add the base hostname.

  ## Parameters
  - _protocol: Protocol (unused, kept for API compatibility)
  - _num_ports: Number of ports (unused, kept for API compatibility)
  """
  def generate_passthrough_hosts(_protocol, _num_ports \\ 100) do
    # The proxy strips ports before matching, so we just need "localhost"
    ["localhost"]
  end

  # Returns {allowed_inbound_protocols, allowed_outbound_protocols}

  # HTTP: only HTTP/1.1 cleartext
  defp protocol_settings(:http), do: {[:http1], [:http1]}

  # HTTPS: HTTPS/1.1 only (TLS with HTTP/1.1)
  defp protocol_settings(:https), do: {[:https1], [:https1]}

  # HTTP/2: all protocols both directions
  defp protocol_settings(:http2), do: {@all_inbound_protocols, @all_outbound_protocols}

  # HTTP/2 cleartext (h2c): only h2c on both sides — no TLS in the picture.
  # Used to isolate HTTP/2 protocol cost from TLS handshake/state-machine cost.
  defp protocol_settings(:http2c), do: {[:h2c], [:h2c]}

  # HTTP1_HTTP2: HTTP/1.1 inbound, all outbound (tests proxy's HTTP/2 upstream capability with H1 client)
  defp protocol_settings(:http1_http2), do: {[:http1, :https1], @all_outbound_protocols}

  # HTTP2_HTTP1: all inbound, HTTP/1.1 outbound (tests HTTP/2 client with HTTP/1 upstream)
  defp protocol_settings(:http2_http1), do: {@all_inbound_protocols, [:http1, :https1]}

  # HTTPS1_HTTPS2: HTTPS/1.1 inbound, all outbound (tests proxy's HTTP/2 upstream capability)
  defp protocol_settings(:https1_https2), do: {[:http1, :https1], @all_outbound_protocols}

  # HTTPS2_HTTPS1: all inbound, HTTP/1.1 outbound (tests HTTP/2 client over TLS with HTTP/1 upstream)
  defp protocol_settings(:https2_https1), do: {@all_inbound_protocols, [:http1, :https1]}

  # WebSocket: HTTP/1.1 + WS protocols inbound, HTTP/1.1 outbound
  defp protocol_settings(:websocket), do: {[:http1, :https1, :ws, :wss], [:http1, :https1]}

  # WebSocket TLS (wss): same shape as :websocket — both inbound HTTPS
  # (CONNECT-MITM) and outbound HTTPS need to be allowed for the relay
  # to connect to the TLS upstream. The actual transport switch is
  # driven by the client doing CONNECT then `:ssl.connect`.
  defp protocol_settings(:websocket_tls), do: {[:http1, :https1, :ws, :wss], [:http1, :https1]}

  # Passthrough protocols: same as regular HTTP/HTTPS
  defp protocol_settings(:http_passthrough), do: {[:http1], [:http1]}
  defp protocol_settings(:https_passthrough), do: {[:https1], [:https1]}

  # Derive outbound_protocol_preference from allowed_outbound_protocols.
  # The proxy code still reads this field for protocol selection and pool sizing.
  defp bridge_h2_to_h1_from_env do
    if System.get_env("LOAD_TEST_BRIDGE_H2_TO_H1") == "true", do: :force_on, else: :auto
  end

  defp derive_outbound_preference(allowed_outbound) do
    has_h2 = :h2 in allowed_outbound or :h2c in allowed_outbound

    if has_h2, do: :http2, else: :http1
  end

  # Derive inbound_protocol_preference from allowed_inbound_protocols.
  # This field is largely superseded by allowed_inbound_protocols_set but is
  # still persisted on the tenant for backwards compatibility.
  defp derive_inbound_preference(allowed_inbound) do
    has_h2 = :h2 in allowed_inbound or :h2c in allowed_inbound

    if has_h2, do: :http2, else: :http1
  end

  # Private functions

  # What a load run changes besides the tenant's settings goes with the
  # Load Test tenant's reset: the pipeline profile (`PipelineProfiles.install/4`;
  # removing it also puts the tenant back into interpreted mode) and a
  # held-bytes budget the run cut (`--held-budget-mb`). Only that tenant's:
  # profiles are installed there alone, the budget is the whole instance's,
  # and removing a profile drops the tenant's compiled version, which another
  # tenant's reset must not do. Both need test mode; without it nothing could
  # have installed or cut them, so a reset skips them rather than log a
  # refusal. A failure is logged; the reset stands.
  defp undo_run_setup(%{name: @tenant_name} = tenant) do
    restore_http2_initial_max_streams()
    ConnectionAdmission.restore_max_connections_per_ip()

    if ScopedEnv.get(:test_mode_enabled, false) == true do
      remove_profiles(tenant.id)
      reset_held_budget()
    end

    :ok
  end

  defp undo_run_setup(_other_tenant), do: :ok

  defp remove_profiles(tenant_id) do
    case PipelineProfiles.remove_all(tenant_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Load Test reset: could not remove the pipeline profile of #{tenant_id}: #{inspect(reason)}"
        )
    end
  end

  defp reset_held_budget do
    case PipelineProbe.reset_budget_limit() do
      {:ok, _before} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Load Test reset: could not restore the held-bytes budget: #{inspect(reason)}"
        )
    end
  end

  @doc """
  Puts the reverse door up for a load run (spec 047, `--door reverse`): the
  Load Test tenant with reverse proxy enabled, a self-signed certificate for
  `#{@reverse_host}` and a site for it whose fixed upstream is `upstream`
  (`%{scheme: "http" | "https", host, port}`), the run's first mock server.

  The site lives in a holder process on this node, built from
  `Conformance.Fixtures`, so teardown runs in their reverse order (site,
  certificate, tenant flag). It ends on `restore_reverse/1`, or when
  `caller` (the load-test process, on its own node) goes away, so a run
  that dies leaves no site behind. Returns `{:ok, %{host, http_port,
  tls_port, holder}}` or `{:error, reason}`.
  """
  @spec enable_reverse_for_run(map(), pid() | nil) :: {:ok, map()} | {:error, term()}
  def enable_reverse_for_run(upstream, caller \\ nil) do
    with {:ok, tenant} when not is_nil(tenant) <- get_tenant(),
         {:ok, api_key} <- ensure_api_key(tenant) do
      api =
        Fixtures.new(
          api_base_url: EndpointConfig.url(),
          api_key: api_key,
          tenant_id: tenant.id,
          tag: "loadtest"
        )

      start_reverse_holder(api, upstream, caller)
    else
      {:ok, nil} ->
        Logger.error("Load Test reverse door: the Load Test tenant does not exist")
        {:error, :tenant_not_found}

      {:error, reason} = error ->
        Logger.error("Load Test reverse door: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Takes down what `enable_reverse_for_run/2` put up. `{:error, :timeout}`
  when the teardown did not finish within 30 s: the site may still be there
  (the conformance fixtures reclaim it on the next run).
  """
  @spec restore_reverse(map() | pid()) :: :ok | {:error, :timeout}
  def restore_reverse(%{holder: holder}), do: restore_reverse(holder)

  def restore_reverse(holder) when is_pid(holder) do
    ref = Process.monitor(holder)
    send(holder, {:reverse_down, self()})

    receive do
      {:reverse_gone, ^holder} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, ^holder, _reason} ->
        :ok
    after
      30_000 ->
        Process.demonitor(ref, [:flush])
        Logger.error("Load Test reverse door: teardown did not finish within 30 s")
        {:error, :timeout}
    end
  end

  defp start_reverse_holder(api, upstream, caller) do
    parent = self()
    log = fn line -> Logger.info(line) end
    config = Application.get_env(:alternera, :reverse_proxy, [])

    site = %{
      host: @reverse_host,
      http_port: Keyword.get(config, :http_port, 8080),
      tls_port: Keyword.get(config, :tls_port, 8443)
    }

    attributes = %{
      upstream_scheme: upstream.scheme,
      upstream_host: upstream.host,
      upstream_port: upstream.port
    }

    holder =
      spawn(fn ->
        watch = if is_pid(caller), do: Process.monitor(caller)

        result =
          Fixtures.with_reverse_proxy_enabled(api, log, fn ->
            Fixtures.with_certificate(api, log, [@reverse_host], fn cert_id ->
              attrs = Map.put(attributes, :server_certificate_id, cert_id)

              Fixtures.with_site(api, log, [@reverse_host], attrs, fn _site_id ->
                send(parent, {:reverse_up, self()})
                await_reverse_down(watch)
              end)
            end)
          end)

        case result do
          {:released, from} when is_pid(from) ->
            send(from, {:reverse_gone, self()})

          {:released, :caller_gone} ->
            Logger.warning("Load Test reverse door: the run went away; site removed")

          {:released, :abandoned} ->
            Logger.warning("Load Test reverse door: a timed-out setup was torn down")

          # A fixture may fail with a reason that is not text; the caller
          # interpolates it into a log line.
          {:error, message} when is_binary(message) ->
            send(parent, {:reverse_failed, self(), message})

          {:error, reason} ->
            send(parent, {:reverse_failed, self(), inspect(reason)})

          other ->
            send(parent, {:reverse_failed, self(), inspect(other)})
        end
      end)

    ref = Process.monitor(holder)

    receive do
      {:reverse_up, ^holder} ->
        Process.demonitor(ref, [:flush])
        {:ok, Map.put(site, :holder, holder)}

      {:reverse_failed, ^holder, message} ->
        Process.demonitor(ref, [:flush])
        Logger.error("Load Test reverse door: #{message}")
        {:error, message}

      {:DOWN, ^ref, :process, ^holder, reason} ->
        Logger.error("Load Test reverse door: setup crashed: #{inspect(reason)}")
        {:error, {:crashed, reason}}
    after
      # Not killed: a killed holder would skip the fixtures' teardown and
      # leave the site, the certificate and the tenant flag behind. Asked to
      # stand down, a holder still setting up finds the request once it is
      # up and tears it all down in order (each fixture call has its own
      # request timeout, so it does get there).
      30_000 ->
        Process.demonitor(ref, [:flush])
        send(holder, {:reverse_down, :abandoned})

        Logger.error(
          "Load Test reverse door: setup timed out; the holder will tear down what it put up"
        )

        {:error, :timeout}
    end
  end

  defp await_reverse_down(watch) do
    receive do
      {:reverse_down, from} -> {:released, from}
      {:DOWN, ^watch, :process, _pid, _reason} -> {:released, :caller_gone}
    end
  end

  defp ensure_tenant do
    case get_tenant() do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.info("Found existing Load Test tenant")
        {:ok, tenant}

      _ ->
        Logger.info("Creating Load Test tenant...")
        create_tenant()
    end
  end

  defp create_tenant do
    Tenant.create(
      %{
        name: @tenant_name,
        disabled: false,
        ignored_hosts: [],
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: [],
        allow_filter_on_masked_data: false,
        redaction_enabled: false,
        redact_headers: [],
        redact_query_params: [],
        redact_body_patterns: [],
        save_large_payload_to_file_domains: [],
        # Skip SSL verification for localhost (mock servers use self-signed certs)
        ssl_skip_verification_hostnames: ["localhost"]
      },
      authorize?: false
    )
  end

  defp ensure_client(tenant) do
    case find_client(tenant) do
      {:ok, client} when not is_nil(client) ->
        Logger.info("Found existing Load Test client")
        ensure_test_control_headers(client)

      _ ->
        Logger.info("Creating Load Test client...")
        create_client(tenant)
    end
  end

  defp find_client(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id and display_name == @client_display_name)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
  end

  defp create_client(tenant) do
    Client.create(
      %{
        display_name: @client_display_name,
        auth_methods: [:ip],
        auth_match: :any,
        active: true,
        test_control_headers: true,
        tenant_id: tenant.id
      },
      authorize?: false,
      tenant: tenant.id
    )
  end

  # Load scenarios send the ALTERNERA-TEST-* headers as this user, which
  # a client has to be opted in to. A user created by an earlier setup is
  # converged, not skipped.
  defp ensure_test_control_headers(%{test_control_headers: true} = client),
    do: {:ok, client}

  defp ensure_test_control_headers(client) do
    Logger.info("Enabling test-control headers for the Load Test client")

    case Client.update(client, %{test_control_headers: true},
           authorize?: false,
           tenant: client.tenant_id
         ) do
      {:ok, updated} ->
        {:ok, updated}

      {:error, error} ->
        Logger.error(
          "Could not enable test-control headers for the Load Test client: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp ensure_api_key(tenant),
    do: ensure_api_key(tenant, Path.join(File.cwd!(), ".load_test_api_key"))

  @doc false
  # The key in `key_file` when the run can use it, else a new one written
  # there. Public for its tests, which must not touch the real key file.
  def ensure_api_key(tenant, key_file) do
    case File.read(key_file) do
      {:ok, content} ->
        content |> String.trim() |> reuse_or_replace(tenant, key_file)

      {:error, :enoent} ->
        create_api_key(tenant, key_file)

      {:error, reason} ->
        Logger.warning(
          "Could not read the Load Test API key file #{key_file} (#{inspect(reason)}); " <>
            "creating a new key"
        )

        create_api_key(tenant, key_file)
    end
  end

  defp reuse_or_replace("", tenant, key_file), do: create_api_key(tenant, key_file)

  defp reuse_or_replace(plaintext, tenant, key_file) do
    case api_key_usable(plaintext, tenant) do
      :ok ->
        Logger.info("Load Test API key already exists in #{key_file}")
        {:ok, plaintext}

      {:unusable, why} ->
        # A key deleted, disabled or expired since it was written, or one the
        # run cannot use, would answer every API call of the run with 401/403.
        Logger.warning("Load Test API key in #{key_file} #{why}; creating a new one")
        create_api_key(tenant, key_file)

      {:error, error} ->
        # Not an answer about the key (the database, say): a new key would
        # leave the old one live behind it, so the setup stops instead.
        {:error, error}
    end
  end

  # Whether the run can use `plaintext`: it signs in as the API key strategy
  # checks it (it exists, is neither disabled nor expired, its user is
  # enabled), it is a tenant_admin key of `tenant`, and its user still holds
  # an enabled tenant_admin membership there, which the test API caps a key's
  # role at on every call (`OperationalApiAccess`). Nothing logged names the
  # key: the query's errors carry its argument.
  defp api_key_usable(plaintext, tenant) do
    User
    |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: plaintext},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [user | _]} ->
        key_fits_tenant(user, tenant)

      {:ok, []} ->
        {:unusable, "no longer signs in"}

      {:error, error} ->
        if authentication_failure?(error) do
          {:unusable, "no longer signs in"}
        else
          Logger.error(
            "Could not check the Load Test API key: #{error_names(error)}; not replacing it"
          )

          {:error, error}
        end
    end
  end

  defp key_fits_tenant(user, tenant) do
    case user.__metadata__[:api_key] do
      %{tenant_id: tenant_id} when tenant_id != tenant.id ->
        {:unusable, "belongs to another tenant"}

      %{role: role} when role != :tenant_admin ->
        {:unusable, "is not a tenant_admin key"}

      _key ->
        case tenant_admin_member?(user.id, tenant.id) do
          {:ok, true} -> :ok
          {:ok, false} -> {:unusable, "belongs to a user who is no longer a tenant_admin there"}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp tenant_admin_member?(user_id, tenant_id) do
    UserTenantMembership
    |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        {:ok,
         Enum.any?(
           memberships,
           &(&1.user_id == user_id and &1.role == :tenant_admin and not &1.disabled)
         )}

      {:error, error} ->
        Logger.error(
          "Could not read the Load Test tenant's memberships: #{error_names(error)}; " <>
            "not replacing the API key"
        )

        {:error, error}
    end
  end

  # A key that does not sign in comes back as an authentication failure,
  # possibly wrapped in an error class.
  defp authentication_failure?(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.any?(&match?(%AshAuthentication.Errors.AuthenticationFailed{}, &1))
  end

  # The error's kinds, which never carry the key the query was given.
  defp error_names(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.map_join(", ", &inspect(&1.__struct__))
  end

  defp create_api_key(tenant, key_file) do
    Logger.info("Creating Load Test API key '#{@api_key_name}'...")

    expires_at = DateTime.add(DateTime.utc_now(), 365 * 24 * 60 * 60, :second)

    case find_setup_user(tenant.id) do
      {:ok, user_id} ->
        case ApiKey.create(
               %{
                 tenant_id: tenant.id,
                 name: @api_key_name,
                 role: :tenant_admin,
                 expires_at: expires_at,
                 user_id: user_id
               },
               authorize?: false
             ) do
          {:ok, api_key} ->
            plaintext = api_key.__metadata__[:plaintext_api_key]
            File.write!(key_file, plaintext)
            Logger.info("Saved Load Test API key to #{key_file}")
            {:ok, plaintext}

          {:error, reason} ->
            Logger.error("Failed to create Load Test API key: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Cannot create Load Test API key — no user available: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Find a user to associate with the programmatically-created API key.
  #
  # The key is a tenant_admin key, and the test API caps a key's role at its
  # user's role in the tenant on every call (OperationalApiAccess), so the
  # user must hold an enabled tenant_admin membership. Prefers the earliest
  # such member. Otherwise it walks the super admins in insertion order — on a
  # Free installation there is one — and gives a membership to the first that
  # has none in this tenant at all: without one the key would work only while
  # the super-admin bypass is licensed. Both choices are ordered, so the same
  # user is picked every run, and the grant is logged by name.
  defp find_setup_user(tenant_id) do
    # `:by_tenant` is the resource's own lookup, sorted by joined_at, so the
    # earliest enabled tenant admin wins.
    UserTenantMembership
    |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        case Enum.find(memberships, &(&1.role == :tenant_admin and not &1.disabled)) do
          %{user_id: user_id} when not is_nil(user_id) -> {:ok, user_id}
          _none -> find_super_admin_member(tenant_id)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp find_super_admin_member(tenant_id) do
    import Ash.Query

    Alternera.Accounts.User
    |> filter(is_super_admin == true)
    |> sort(inserted_at: :asc)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, []} ->
        {:error,
         "no user found — create a user with Load Test tenant membership or a super admin first"}

      {:ok, users} ->
        grant_to_first_free(users, tenant_id)

      {:error, error} ->
        {:error, error}
    end
  end

  # A super admin whose membership here somebody chose deliberately is left
  # alone, so try the next one: with two super admins, one holding a disabled
  # or lower-role membership, setup used to stop and ask for a manual grant
  # while the other could have taken the key. Only the last refusal is
  # reported, since it is the one that leaves nothing else to try.
  defp grant_to_first_free([user], tenant_id) do
    with :ok <- grant_missing_membership(user, tenant_id), do: {:ok, user.id}
  end

  defp grant_to_first_free([user | rest], tenant_id) do
    case grant_missing_membership(user, tenant_id) do
      :ok -> {:ok, user.id}
      {:error, _reason} -> grant_to_first_free(rest, tenant_id)
    end
  end

  # Only ever adds a membership. A super admin who already has one here with a
  # lower role, or a disabled one, has it for a reason somebody chose; setup
  # leaves it alone and says what to do instead of overriding it.
  defp grant_missing_membership(user, tenant_id) do
    actor = Alternera.SystemActor.new()

    # `:by_user_and_tenant` deliberately sees disabled rows — which is the
    # case this has to recognise rather than overwrite.
    case UserTenantMembership.by_user_and_tenant(user.id, tenant_id, actor: actor) do
      {:ok, []} ->
        create_setup_membership(user, tenant_id, actor)

      {:ok, [membership | _]} ->
        state = if membership.disabled, do: "disabled #{membership.role}", else: membership.role

        reason =
          "super admin #{user.email} (#{user.id}) already has a #{state} membership in the " <>
            "Load Test tenant, left unchanged — grant a tenant_admin membership there by hand"

        Logger.error("Load Test API key not created: #{reason}")
        {:error, reason}

      {:error, error} ->
        Logger.error(
          "Could not read the Load Test membership of super admin #{user.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp create_setup_membership(user, tenant_id, actor) do
    UserTenantMembership.create(
      %{user_id: user.id, tenant_id: tenant_id, role: :tenant_admin},
      actor: actor
    )
    |> case do
      {:ok, _membership} ->
        Logger.warning(
          "Gave super admin #{user.email} (#{user.id}) a tenant_admin membership in the " <>
            "Load Test tenant so the Load Test API key works"
        )

        :ok

      {:error, error} ->
        Logger.error(
          "Failed to give super admin #{user.id} a Load Test membership: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp ensure_ip_address(client, tenant) do
    case find_ip_address(client, tenant) do
      {:ok, ip} when not is_nil(ip) ->
        Logger.info("Found existing IP authorization for #{@load_test_ip}")
        {:ok, ip}

      _ ->
        Logger.info("Creating IP authorization for #{@load_test_ip}...")
        create_ip_address(client, tenant)
    end
  end

  defp find_ip_address(client, tenant) do
    ProxyIpAddress
    |> Ash.Query.filter(client_id == ^client.id and ip_address == @load_test_ip)
    |> Ash.read_one(authorize?: false, tenant: tenant.id)
  end

  defp create_ip_address(client, tenant) do
    ProxyIpAddress.create(
      %{
        ip_address: @load_test_ip,
        client_id: client.id,
        tenant_id: tenant.id,
        active: true,
        description: "Load test client IP"
      },
      authorize?: false,
      tenant: tenant.id
    )
  end

  defp short_id(uuid) when is_binary(uuid) do
    String.slice(uuid, 0, 8) <> "..."
  end

  # ============================================================================
  # Phase 3: API-compatible functions with tenant_id parameter
  # ============================================================================

  @doc """
  Configures a specific tenant for a protocol (API version).
  Accepts tenant_id as second parameter for remote testing API.
  """
  def configure_for_protocol(protocol, tenant_id) when is_binary(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} when not is_nil(tenant) ->
        {allowed_inbound, allowed_outbound} = protocol_settings(protocol)

        Logger.info(
          "Configuring tenant #{short_id(tenant_id)} for #{protocol}: inbound=#{inspect(allowed_inbound)}, outbound=#{inspect(allowed_outbound)}"
        )

        # Disable HTTP/1.1 fallback for load testing (see configure_for_protocol/1 for details)
        disable_fallback =
          protocol in [
            :http2,
            :http2c,
            :http1_http2,
            :http2_http1,
            :https1_https2,
            :https2_https1
          ]

        result =
          Tenant.update(
            tenant,
            %{
              allowed_inbound_protocols: allowed_inbound,
              allowed_outbound_protocols: allowed_outbound,
              protocol_bridging: :any,
              allowed_protocol_bridges: [],
              http2_fallback_to_http1: !disable_fallback,
              outbound_protocol_preference: derive_outbound_preference(allowed_outbound),
              inbound_protocol_preference: derive_inbound_preference(allowed_inbound)
            },
            authorize?: false
          )

        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            {:ok, updated_tenant}

          error ->
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Resets a specific tenant to default settings (API version).
  """
  def reset_tenant_settings(tenant_id) when is_binary(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.info("Resetting tenant #{short_id(tenant_id)} to default settings...")

        result =
          Tenant.update(
            tenant,
            @default_tenant_settings,
            authorize?: false
          )

        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            undo_run_setup(updated_tenant)
            {:ok, updated_tenant}

          error ->
            Logger.error("Failed to reset tenant #{short_id(tenant_id)}: #{inspect(error)}")
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Configures passthrough hosts for a specific tenant (API version).
  """
  def configure_passthrough_hosts(hosts, tenant_id)
      when is_list(hosts) and is_binary(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.info(
          "Configuring passthrough hosts for tenant #{short_id(tenant_id)}: #{inspect(hosts)}"
        )

        result =
          Tenant.update(
            tenant,
            %{ignored_hosts: hosts},
            authorize?: false
          )

        case result do
          {:ok, updated_tenant} ->
            Alternera.SettingsCache.update_tenant_settings_sync(
              updated_tenant.id,
              updated_tenant
            )

            {:ok, updated_tenant}

          error ->
            error
        end

      {:ok, nil} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Clears passthrough hosts for a specific tenant (API version).
  """
  def clear_passthrough_hosts(tenant_id) when is_binary(tenant_id) do
    configure_passthrough_hosts([], tenant_id)
  end
end
