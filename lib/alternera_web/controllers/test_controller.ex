defmodule AlterneraWeb.TestController do
  @moduledoc """
  API endpoints for remote system test configuration and data access.

  ## Security

  These endpoints are disabled by default and protected by three layers:

  1. **`test_mode_enabled` config flag** (default: `false`) — when false, ALL
     endpoints return 403 Forbidden immediately. The flag is off in production
     and off in development by default. Only enable it temporarily when running
     system tests against a remote server.

  2. **API key authentication** — the `:tenant_api` pipeline runs
     `AshAuthentication.Strategy.ApiKey.Plug` against the User resource; the
     key's record, with its tenant and role, rides on the actor's metadata.

  3. **Tenant and role** — every endpoint that names a tenant (the `:id` path
     segment, or `tenant_id`) goes through `AlterneraWeb.OperationalApiAccess`:
     the key must reach that tenant and its effective role (the lower of the
     key's role and its user's role there) must be high enough. Test mode is
     always on here, so a tenant-bound key may reach another tenant where its
     user holds that role through an enabled membership. Required roles: `tenant_admin` for anything that
     changes tenant settings, pauses rate limiting or seeds
     the IP cache with a tenant (the same bar the resources' own policies
     set); `developer` to compile pipelines, mint test identities or read the tenant CA; any
     role to read exchanges, pipeline executions, compilation state and
     rate-limit stats. The installation-wide endpoints (the metrics report,
     engine stats, the client cache, passthrough flush) name no tenant and
     need only a valid key. Four of them do not, because what they change
     belongs to every tenant at once: `force-refresh-ip-cache`, whose reset
     empties every tenant's IP cache and the per-address auth rate limits with
     it; `clear-rate-limit`, which lifts one address's failed-authentication
     block; and `metrics/enable` and `metrics/disable`, the one switch behind
     every tenant's collection. All four are judged installation-wide —
     `tenant_admin` in the key's own tenant, or the licensed super-admin
     bypass.

  All authorised requests are audit-logged with IP and user-agent.

  **WARNING: These endpoints allow reconfiguring tenant settings (protocol
  preferences, passthrough hosts) and querying recorded HTTP exchanges.
  Never enable `test_mode_enabled` in production.**

  ## Endpoints

  ### Tenant Configuration
  - POST /api/test/tenants/:id/configure - Configure tenant for specific protocol
  - POST /api/test/tenants/:id/reset - Reset tenant to default settings
  - POST /api/test/tenants/:id/passthrough - Configure passthrough hosts
  - POST /api/test/tenants/:id/passthrough/clear - Clear passthrough hosts

  ### Performance Metrics (global, not tenant-scoped)
  - POST /api/test/metrics/enable - Enable metrics collection
  - POST /api/test/metrics/disable - Disable metrics collection
  - GET /api/test/metrics/report - Get current metrics report

  ### Exchange Queries
  - GET /api/test/exchanges - Query exchanges (API key's tenant, or `?tenant_id=`)
  - GET /api/test/exchanges/:id - Get specific exchange (API key's tenant, or `?tenant_id=`)

  ### Pipelines (compilation & evaluation)
  - POST /api/test/pipelines/compile-and-activate - Compile and activate pipelines
  - POST /api/test/pipelines/deactivate-compiled - Deactivate compiled mode
  - GET  /api/test/pipelines/evaluation-mode - Get current evaluation mode
  - GET  /api/test/pipelines/compilation-status - Get compilation status
  - GET  /api/test/pipelines/engine-stats - Get routing engine stats

  ### Test Identities
  - POST /api/test/tenants/:id/test-identities - Mint basic-auth clients
  - POST /api/test/tenants/:id/test-client-certs - Register a client-certificate identity
  - GET  /api/test/tenants/:id/ca - The tenant's active MITM CA certificate (PEM)

  ### Auth & Rate Limiting
  - POST /api/test/auth/clear-rate-limit - Clear auth rate limit for an IP
  - POST /api/test/auth/invalidate-client-cache - Invalidate client cache
  - POST /api/test/auth/force-refresh-ip-cache - Force refresh IP auth cache
  - POST /api/test/rate-limiting/pause - Pause rate limiting
  - POST /api/test/rate-limiting/resume - Resume rate limiting
  - GET  /api/test/rate-limiting/stats - Get rate limit stats

  ### Other
  - POST /api/test/passthrough-stats/flush - Flush passthrough stats to DB
  - GET  /api/test/pipeline-executions - List pipeline executions
  """

  use AlterneraWeb, :controller
  require Logger

  import Ecto.Query

  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TraceContext
  alias Alternera.SSL.TenantCertificate
  alias Alternera.Telemetry.PerformanceMetrics
  alias Alternera.Testing.LoadTestSetup
  alias AlterneraWeb.OperationalApiAccess
  alias AlterneraWeb.Plugs.AuthorizeApiTenant

  @envelope :error

  # Plugs run in order: test mode check, tenant access, audit logging
  # API key authentication is handled by the :tenant_api pipeline in the router
  plug :verify_test_mode_enabled

  # The exchange reads resolve their tenant in the action, since it defaults
  # to the key's own.
  plug AuthorizeApiTenant,
       [role: :tenant_admin, param: "id", envelope: @envelope]
       when action in [
              :configure_tenant,
              :reset_tenant,
              :configure_passthrough,
              :clear_passthrough
            ]

  plug AuthorizeApiTenant,
       [role: :developer, param: "id", envelope: @envelope]
       when action in [:mint_test_identities, :mint_test_client_cert, :tenant_ca]

  plug AuthorizeApiTenant,
       [role: :tenant_admin, param: "tenant_id", envelope: @envelope]
       when action in [:pause_rate_limiting, :resume_rate_limiting]

  # Compiling pipelines is a pipeline write, a developer's as a tenant admin's.
  plug AuthorizeApiTenant,
       [role: :developer, param: "tenant_id", envelope: @envelope]
       when action in [:compile_and_activate, :deactivate_compiled]

  # force-refresh-ip-cache takes a tenant only to seed one entry. The reset
  # itself is installation-wide whether or not one is named, so a request that
  # names none is judged installation-wide rather than waved through: it
  # empties every tenant's cached entries and the per-IP auth rate limits with
  # them, which is not something a log_viewer key in one tenant may do to the
  # rest of the installation.
  plug AuthorizeApiTenant,
       [
         role: :tenant_admin,
         param: "tenant_id",
         envelope: @envelope,
         without_tenant: {:installation, :tenant_admin}
       ]
       when action in [:force_refresh_ip_cache]

  # `AuthRateLimiter` is keyed on client address, not tenant, so clearing an
  # address's failed-authentication block reaches past every tenant — the same
  # effect `SystemController.reset_rate_limits/2` refuses a `tenant_admin` key
  # outright. The system tests need it (they provoke the block on purpose and
  # then clear it), so it is gated rather than removed, at the bar its
  # neighbours use.
  plug :authorize_installation, :tenant_admin when action in [:clear_auth_rate_limit]

  # Metrics collection is one switch for the whole installation, and turning it
  # off detaches the telemetry handlers every tenant's numbers come from.
  # `PerformanceMetrics.disable/0` also writes the state to `:persistent_term`,
  # so it outlives the call, and nothing in the UI turns it back on — the
  # sibling endpoint or a restart is the whole recovery path. `enable/0` starts
  # by resetting the metrics, so flipping the switch back discards the window
  # rather than resuming it. None of that is a `log_viewer`'s to do to the
  # tenants beside it.
  plug :authorize_installation, :tenant_admin when action in [:enable_metrics, :disable_metrics]

  plug AuthorizeApiTenant,
       [role: :log_viewer, param: "tenant_id", envelope: @envelope]
       when action in [
              :get_evaluation_mode,
              :get_compilation_status,
              :get_rate_limit_stats,
              :list_pipeline_executions
            ]

  plug :audit_log_request

  # Names no tenant: the key's own is the scope. See
  # `AuthorizeApiTenant.authorize_installation/3`.
  defp authorize_installation(conn, required_role),
    do: AuthorizeApiTenant.authorize_installation(conn, required_role, @envelope)

  # ============================================================================
  # Security Plugs
  # ============================================================================

  defp verify_test_mode_enabled(conn, _opts) do
    if OperationalApiAccess.test_mode?() do
      conn
    else
      conn
      |> put_status(:forbidden)
      |> json(%{
        error: "Test mode not enabled",
        message: "Test API endpoints are only available when :test_mode_enabled is true in config"
      })
      |> halt()
    end
  end

  defp audit_log_request(conn, _opts) do
    # Log all test API access for security audit trail
    Logger.info(
      "Test API access: #{conn.method} #{conn.request_path}",
      remote_ip: get_remote_ip(conn),
      user_agent: get_user_agent(conn)
    )

    conn
  end

  defp get_remote_ip(conn) do
    # Only use conn.remote_ip (set by the web server) - don't trust X-Forwarded-For
    # as it's user-controlled and can be spoofed for audit log pollution
    to_string(:inet_parse.ntoa(conn.remote_ip))
  end

  defp get_user_agent(conn) do
    case get_req_header(conn, "user-agent") do
      [ua | _] -> ua
      [] -> "unknown"
    end
  end

  # ============================================================================
  # Tenant Configuration Endpoints
  # ============================================================================

  @doc """
  POST /api/test/tenants/:id/configure

  Configure a tenant for a specific protocol (used by load tests).

  ## Request Body
  ```json
  {
    "protocol": "http" | "https" | "http2" | "websocket"
  }
  ```

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def configure_tenant(conn, %{"id" => tenant_id} = params) do
    protocol_str = params["protocol"] || params[:protocol]

    valid_protocols =
      ~w(http https http2 http2c websocket websocket_tls http1_http2 http2_http1 https1_https2 https2_https1 http_passthrough https_passthrough)

    protocol =
      if protocol_str in valid_protocols do
        String.to_existing_atom(protocol_str)
      end

    if is_nil(protocol) do
      conn
      |> put_status(:bad_request)
      |> json(%{error: "Invalid protocol. Must be one of: #{Enum.join(valid_protocols, ", ")}"})
    else
      case LoadTestSetup.configure_for_protocol(protocol, tenant_id) do
        {:ok, tenant} ->
          conn
          |> put_status(:ok)
          |> json(%{
            success: true,
            tenant: %{
              id: tenant.id,
              name: tenant.name,
              allowed_inbound_protocols: Enum.map(tenant.allowed_inbound_protocols, &to_string/1),
              allowed_outbound_protocols:
                Enum.map(tenant.allowed_outbound_protocols, &to_string/1),
              protocol_bridging: to_string(tenant.protocol_bridging)
            }
          })

        {:error, reason} ->
          Logger.error("Failed to configure tenant: #{inspect(reason)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "Failed to configure tenant"})
      end
    end
  end

  @doc """
  POST /api/test/tenants/:id/reset

  Reset tenant to default settings.

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def reset_tenant(conn, %{"id" => tenant_id}) do
    case LoadTestSetup.reset_tenant_settings(tenant_id) do
      {:ok, tenant} ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          tenant: %{
            id: tenant.id,
            name: tenant.name
          }
        })

      {:error, reason} ->
        Logger.error("Failed to reset tenant: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to reset tenant"})
    end
  end

  @doc """
  POST /api/test/tenants/:id/passthrough

  Configure passthrough hosts for a tenant.

  ## Request Body
  ```json
  {
    "hosts": ["example.com", "api.example.com"]
  }
  ```

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def configure_passthrough(conn, %{"id" => tenant_id, "hosts" => hosts}) when is_list(hosts) do
    case LoadTestSetup.configure_passthrough_hosts(hosts, tenant_id) do
      {:ok, tenant} ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          tenant: %{
            id: tenant.id,
            name: tenant.name,
            ignored_hosts: tenant.ignored_hosts
          }
        })

      {:error, reason} ->
        Logger.error("Failed to configure passthrough: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to configure passthrough"})
    end
  end

  def configure_passthrough(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing or invalid 'hosts' parameter (must be an array)"})
  end

  @doc """
  POST /api/test/tenants/:id/passthrough/clear

  Clear all passthrough hosts for a tenant.

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def clear_passthrough(conn, %{"id" => tenant_id}) do
    case LoadTestSetup.clear_passthrough_hosts(tenant_id) do
      {:ok, tenant} ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          tenant: %{
            id: tenant.id,
            name: tenant.name,
            ignored_hosts: tenant.ignored_hosts
          }
        })

      {:error, reason} ->
        Logger.error("Failed to clear passthrough hosts: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to clear passthrough hosts"})
    end
  end

  # ============================================================================
  # Test Identity Minting (027, FR-050)
  # ============================================================================

  @minted_identity_prefix "Minted Test Identity"
  @minted_cert_identity_prefix "Minted Test Cert Identity"
  @max_minted_identities 8

  @doc """
  GET /api/test/tenants/:id/ca

  Returns the tenant's ACTIVE interception CA as PEM, or `null` when the
  tenant has none.

  A test client that goes through the proxy over TLS is talking to a
  certificate this CA minted, so it must trust this CA or the handshake dies
  with `certificate_unknown` and every request fails for a reason that looks
  nothing like a trust problem (Maven, for one, reports it as a missing
  plugin). `certificate: null` is a legitimate answer, not an error: a tenant
  with no active CA is not intercepted at all, and the client needs no extra
  trust.

  Public PEM only — the CA private key is never served.
  """
  def tenant_ca(conn, %{"id" => tenant_id}) do
    case TenantCertificate.get_active_for_tenant(
           %{tenant_id: tenant_id},
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, %{ca_cert_pem: pem, name: name}} ->
        json(conn, %{certificate: pem, name: name})

      {:ok, nil} ->
        json(conn, %{certificate: nil, name: nil})

      # Ash wraps the NotFound in an Invalid; "no active CA" is a legitimate
      # answer here, not a failure.
      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} ->
        json(conn, %{certificate: nil, name: nil})

      {:error, %Ash.Error.Query.NotFound{}} ->
        json(conn, %{certificate: nil, name: nil})

      {:error, reason} ->
        Logger.error("Failed to read active CA for tenant #{tenant_id}: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to read the tenant's active certificate"})
    end
  end

  @doc """
  POST /api/test/tenants/:id/test-identities

  Creates (or rotates) basic-auth clients for the tenant and returns
  their plaintext credentials ONCE. Re-minting removes the tenant's previous
  minted set, so credentials are per-run and never accumulate. Used by the
  test suites' basic-auth identity mode (portable across hosts, unlike
  source-IP binding).
  """
  def mint_test_identities(conn, %{"id" => tenant_id} = params) do
    count = params["count"] || 1

    with :ok <- validate_identity_count(count),
         {:ok, identities} <- rotate_minted_identities(tenant_id, count) do
      json(conn, %{identities: identities, count: length(identities)})
    else
      {:error, :invalid_count} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "count must be an integer between 1 and #{@max_minted_identities}"})

      {:error, reason} ->
        Logger.error("Failed to mint test identities for tenant #{tenant_id}: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to mint test identities"})
    end
  end

  defp validate_identity_count(count)
       when is_integer(count) and count >= 1 and count <= @max_minted_identities,
       do: :ok

  defp validate_identity_count(_count), do: {:error, :invalid_count}

  defp rotate_minted_identities(tenant_id, count) do
    actor = Alternera.SystemActor.new()

    # Deliberately NOT wrapped in a surrounding transaction.
    #
    # Client runs `InvalidateClientAuthCache` and
    # `RefreshProxyClientCertStore` as `after_transaction` hooks, which exist
    # to take effect once a write has COMMITTED. Inside a surrounding
    # transaction they run early — refreshing caches and the per-node cert
    # store from uncommitted state — and Ash cannot dispatch their
    # notifications at all. Silencing those warnings would leave both problems
    # in place.
    #
    # PR #70 asked for atomicity so a mid-batch failure cannot leave identities
    # whose credentials were never returned to the caller. That intent is kept
    # by compensating explicitly instead: see `create_minted_identities/3`,
    # which destroys what it created before returning the error.
    with :ok <- destroy_previous_minted(tenant_id, actor) do
      create_minted_identities(tenant_id, count, actor)
    end
  end

  # Creates the batch one identity at a time, undoing its own work if any of
  # them fails. This is what replaces the surrounding transaction: an identity
  # whose credentials were never returned to the caller must not survive the
  # failed request (PR #70). Compensation is best-effort — anything it cannot
  # remove is rotated away by the next mint, since `destroy_previous_minted/2`
  # matches on the display-name prefix.
  defp create_minted_identities(tenant_id, count, actor) do
    1..count
    |> Enum.reduce_while({:ok, []}, fn n, {:ok, created} ->
      case create_minted_identity(tenant_id, n, actor) do
        {:ok, client} ->
          {:cont, {:ok, [client | created]}}

        {:error, error} ->
          Enum.each(
            created,
            &remove_or_deactivate_minted(&1, actor, tenant_id, @minted_identity_prefix)
          )

          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, created} ->
        identities =
          created
          |> Enum.reverse()
          |> Enum.map(&%{username: &1.username, password: &1.__metadata__[:plaintext_password]})

        {:ok, identities}

      {:error, error} ->
        {:error, error}
    end
  end

  defp create_minted_identity(tenant_id, n, actor) do
    Alternera.Accounts.Client
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        display_name: minted_name("#{@minted_identity_prefix} #{n}"),
        auth_methods: [:password],
        auth_match: :any,
        active: true,
        # The suites that run as these identities create and delete their
        # mocks with the test-control headers.
        test_control_headers: true
      },
      actor: actor
    )
    |> Ash.create(tenant: tenant_id)
  end

  # A minted user's display name: its prefix and a random suffix. Display
  # names are unique in a tenant, and two runs minting in one tenant at the
  # same time would otherwise both create `Minted Test Identity 1` and the
  # second would be refused. The rotations find their users by the prefix.
  defp minted_name(base),
    do: "#{base} #{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

  defp destroy_previous_minted(tenant_id, actor) do
    require Ash.Query

    # Every minted identity goes, inactive ones included: the delete reads no
    # traffic table, so there is no longer a reason to skip the rows an
    # earlier guarded destroy refused and left deactivated.
    case Alternera.Accounts.Client
         |> Ash.Query.filter(contains(display_name, @minted_identity_prefix))
         |> Ash.read(actor: actor, tenant: tenant_id) do
      {:ok, previous} ->
        previous
        # Multitenancy is attribute-based with global? true — double-check
        # ownership so a global read can never delete another tenant's users
        |> Enum.filter(&(&1.tenant_id == tenant_id))
        |> Enum.each(&remove_or_deactivate_minted(&1, actor, tenant_id, @minted_identity_prefix))

        :ok

      {:error, error} ->
        {:error, error}
    end
  end

  # `:destroy_minted_test_identity`, not `:destroy`: a minted identity is a
  # fixture and goes even if it served traffic. The guarded `:destroy` would
  # leave every recently used one behind and pay an existence probe against
  # the traffic table for each of them on every mint.
  #
  # Deactivation is the fallback for a delete that fails, and it is full
  # revocation: auth requires active == true and the update invalidates the
  # auth cache.
  #
  # Callers run outside any surrounding transaction, so Ash dispatches each
  # write's notifications itself and its after_transaction hooks (auth-cache
  # invalidation, cert-store refresh) fire against committed state.
  defp remove_or_deactivate_minted(client, actor, tenant_id, prefix) do
    case Ash.destroy(client,
           action: :destroy_minted_test_identity,
           actor: actor,
           tenant: tenant_id
         ) do
      :ok ->
        :ok

      {:error, destroy_error} ->
        Logger.warning(
          "Could not delete previous minted identity #{client.username}, " <>
            "deactivating it instead: #{inspect(destroy_error)}"
        )

        # Renamed too, so the name is free for nothing that matches it by
        # chance. It keeps the prefix of the rotation it belongs to
        # (`prefix`), so that rotation, and only that one, tries the delete
        # once more.
        retired = "#{prefix} retired #{String.slice(client.id, 0, 8)}"

        case client
             |> Ash.Changeset.for_update(:update, %{active: false, display_name: retired},
               actor: actor
             )
             |> Ash.update(tenant: tenant_id) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Failed to deactivate previous minted identity #{client.username}: #{inspect(error)}"
            )
        end
    end
  end

  @doc """
  POST /api/test/tenants/:id/test-client-certs

  Registers a caller-supplied public certificate as a client-certificate
  identity for the tenant (029), so load and system tests can authenticate
  on the secure forward proxy's TLS leg.

  The caller generates the keypair and sends only `cert_pem` — the private
  key never reaches this endpoint, which is why this exists instead of the
  resource's own `:generate` action (that one mints the key server-side and
  would have to ship it back over the wire).

  Rotates on every call: previous minted certificates and their clients
  are removed first, so a run never inherits an identity from an earlier one.
  """
  def mint_test_client_cert(conn, %{"id" => tenant_id} = params) do
    case rotate_minted_client_cert(tenant_id, params["cert_pem"]) do
      {:ok, certificate} ->
        json(conn, %{
          id: certificate.id,
          fingerprint_sha256: certificate.fingerprint_sha256,
          subject: certificate.subject,
          valid_until: certificate.valid_until,
          client_id: certificate.client_id
        })

      {:error, :cert_pem_required} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "cert_pem is required (PEM-encoded X.509 certificate)"})

      {:error, reason} ->
        Logger.error(
          "Failed to mint test client certificate for tenant #{tenant_id}: #{inspect(reason)}"
        )

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to mint test client certificate"})
    end
  end

  defp rotate_minted_client_cert(_tenant_id, cert_pem)
       when not is_binary(cert_pem) or cert_pem == "",
       do: {:error, :cert_pem_required}

  defp rotate_minted_client_cert(tenant_id, cert_pem) do
    actor = Alternera.SystemActor.new()

    # Deliberately NOT wrapped in a surrounding transaction, unlike
    # rotate_minted_identities/2.
    #
    # `ProxyClientCertificate.create` refreshes the per-node
    # `ProxyClientCertStore` from an `after_transaction` hook that reads the
    # database IN THE CALLER PROCESS. Inside a surrounding transaction that
    # read runs on the transaction's own connection, so it sees UNCOMMITTED
    # rows and caches them before the commit — and a subsequent rollback would
    # leave the node holding a certificate that does not exist, which the
    # handshake path would happily authenticate. Atomicity here is worth much
    # less than that: the failure it would prevent is a client with no
    # certificate, which authenticates nobody and is rotated away by the next
    # call.
    with :ok <- destroy_previous_minted_client_certs(tenant_id, actor),
         {:ok, client} <- create_minted_cert_user(tenant_id, actor) do
      create_minted_client_cert(tenant_id, cert_pem, client, actor)
    end
  end

  defp create_minted_cert_user(tenant_id, actor) do
    Alternera.Accounts.Client
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        display_name: minted_name(@minted_cert_identity_prefix),
        # Certificate identity ONLY: with :password or :ip also enabled, a
        # run could authenticate by another route and the measurement would
        # silently stop being about client certificates.
        auth_methods: [:client_cert],
        auth_match: :any,
        active: true,
        # As for the minted password identities: the suites that run as
        # this one drive their mocks with the test-control headers.
        test_control_headers: true
      },
      actor: actor
    )
    |> Ash.create(tenant: tenant_id)
  end

  defp create_minted_client_cert(tenant_id, cert_pem, client, actor) do
    Alternera.SSL.ProxyClientCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: @minted_cert_identity_prefix,
        description: "Minted by the test API — rotated on every run",
        cert_pem: cert_pem,
        client_id: client.id
      },
      actor: actor
    )
    |> Ash.create(tenant: tenant_id)
  end

  # Certificates first, then their users: the certificate references the
  # client, so the reverse order would trip the foreign key.
  defp destroy_previous_minted_client_certs(tenant_id, actor) do
    require Ash.Query

    with {:ok, certificates} <-
           Alternera.SSL.ProxyClientCertificate
           |> Ash.Query.filter(name == ^@minted_cert_identity_prefix)
           |> Ash.read(actor: actor, tenant: tenant_id),
         :ok <- destroy_all(certificates, tenant_id, actor, "client certificate") do
      destroy_previous_minted_cert_users(tenant_id, actor)
    end
  end

  defp destroy_previous_minted_cert_users(tenant_id, actor) do
    require Ash.Query

    case Alternera.Accounts.Client
         |> Ash.Query.filter(contains(display_name, @minted_cert_identity_prefix))
         |> Ash.read(actor: actor, tenant: tenant_id) do
      {:ok, previous} ->
        previous
        # Multitenancy is attribute-based with global? true — same
        # double-check as destroy_previous_minted/2.
        |> Enum.filter(&(&1.tenant_id == tenant_id))
        |> Enum.each(
          &remove_or_deactivate_minted(&1, actor, tenant_id, @minted_cert_identity_prefix)
        )

        :ok

      {:error, error} ->
        {:error, error}
    end
  end

  defp destroy_all(records, tenant_id, actor, label) do
    Enum.reduce_while(records, :ok, fn record, :ok ->
      case Ash.destroy(record, actor: actor, tenant: tenant_id) do
        :ok ->
          {:cont, :ok}

        {:error, error} ->
          Logger.error("Failed to destroy previous minted #{label}: #{inspect(error)}")
          {:halt, {:error, error}}
      end
    end)
  end

  # ============================================================================
  # Performance Metrics Endpoints
  # ============================================================================

  @doc """
  POST /api/test/metrics/enable

  Enable performance metrics collection.

  Judged installation-wide: `tenant_admin` in the key's own tenant, or the
  licensed super-admin bypass. Collection is one switch for every tenant, and
  this end of it is not the harmless one — `PerformanceMetrics.enable/0`
  starts by resetting the metrics, so calling it on a running installation
  throws the current window away.
  """
  def enable_metrics(conn, _params) do
    case PerformanceMetrics.enable() do
      :ok ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, enabled: true})

      :disabled ->
        Logger.warning("Metrics enable requested but the :metrics feature is not licensed")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Performance metrics feature is not enabled (requires PRO licensing)"})

      {:error, reason} ->
        Logger.error("Failed to enable metrics: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to enable metrics"})
    end
  end

  @doc """
  POST /api/test/metrics/disable

  Disable performance metrics collection.

  Judged installation-wide, like `metrics/enable`. This detaches the telemetry
  handlers every tenant's numbers come from, writes the off state to
  `:persistent_term` so it outlives the call, and has no counterpart in the
  UI — the sibling endpoint or a restart is the whole way back.
  """
  def disable_metrics(conn, _params) do
    case PerformanceMetrics.disable() do
      :ok ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, enabled: false})

      :disabled ->
        # Feature off ⇒ nothing collecting; treat as already disabled
        conn
        |> put_status(:ok)
        |> json(%{success: true, enabled: false})

      {:error, reason} ->
        Logger.error("Failed to disable metrics: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to disable metrics"})
    end
  end

  @doc """
  GET /api/test/metrics/report

  Get current performance metrics report.
  """
  def get_metrics(conn, _params) do
    # The raw GenServer state is NOT JSON-safe (it accumulates lists of
    # {tenant_id, duration} tuples and tuple-keyed maps) — encoding it 500ed
    # as soon as any traffic had been recorded. The summary is the meaningful,
    # JSON-safe report (same shape TestWorker persists as server_metrics).
    metrics = PerformanceMetrics.get_metrics_summary() || %{}
    json(conn, %{success: true, metrics: metrics})
  end

  # ============================================================================
  # Exchange Query Endpoints
  # ============================================================================

  @doc """
  GET /api/test/exchanges

  Query exchanges with filters.

  ## Query Parameters
  - test_id: Filter by x-test-request-id header value
  - status: Filter by HTTP status code
  - trace_id: Only the exchanges of this trace (`Proxy.TraceContext`): 32 hex
    digits, a UUID or a whole traceparent; an invalid value finds nothing
  - limit: Max results (default: 100, max: 1000)
  - offset: Pagination offset (default: 0)

  ## Response
  ```json
  {
    "success": true,
    "exchanges": [...],
    "count": 10
  }
  ```
  """
  def list_exchanges(conn, params) do
    case resolve_exchange_tenant(conn, params) do
      {:ok, tenant_id} -> do_list_exchanges(conn, params, tenant_id)
      {:error, reason} -> AuthorizeApiTenant.refuse(conn, reason, @envelope)
    end
  end

  # Resolves which tenant an exchange read is scoped to: `?tenant_id=` when
  # given, the key's own tenant otherwise. The suite records traffic under
  # "System Test 2" as well as "System Test", so the runner's key (bound to
  # the first) reads both — through the test-mode allowance in
  # `OperationalApiAccess`, which lets it reach only tenants its user holds a
  # role in.
  defp resolve_exchange_tenant(conn, params) do
    actor = Ash.PlugHelpers.get_actor(conn)

    case params["tenant_id"] || OperationalApiAccess.key_tenant_id(actor) do
      nil -> {:error, :tenant_id_required}
      tenant_id -> OperationalApiAccess.authorize(actor, tenant_id, :log_viewer)
    end
  end

  defp do_list_exchanges(conn, params, tenant_id) do
    test_id = params["test_id"]
    status = params["status"]
    limit = min(parse_int(params["limit"], 100), 1000)
    offset = parse_int(params["offset"], 0)
    # Time window cutoff. Defaults to last 5 minutes so the planner can use
    # the (tenant_id, requested_at) index and skip older partitions instead
    # of scanning every row in every weekly partition for the JSONB filter.
    # Tests that need a wider window can pass `since_seconds` explicitly.
    since_seconds = parse_int(params["since_seconds"], 300)
    # Avoid DateTime.add/4's tz-database dependency by computing the cutoff
    # via Unix seconds.
    cutoff = DateTime.from_unix!(System.os_time(:second) - since_seconds)

    query =
      from(e in HttpExchange,
        where: e.tenant_id == ^tenant_id and e.requested_at >= ^cutoff
      )

    query =
      if is_binary(test_id) and test_id != "" do
        # Substring, not equality: make_proxy_request always adds a generated
        # x-test-request-id, so a caller-supplied one records as a
        # comma-joined multi-value header. Mirrors the suite's DB fallback
        # (SystemTestHelper.database_get_exchanges). The guard matters:
        # position('' in x) is 1, so an empty test_id would match every row.
        from e in query,
          where:
            fragment(
              "position(? in coalesce(?->>'x-test-request-id', '')) > 0",
              ^test_id,
              e.request_headers
            )
      else
        query
      end

    query = filter_trace(query, params["trace_id"])

    query =
      if status do
        status_int = parse_int(status, nil)

        if status_int do
          from e in query, where: e.status_code == ^status_int
        else
          query
        end
      else
        query
      end

    query =
      from e in query,
        order_by: [desc: e.created_at],
        limit: ^limit,
        offset: ^offset

    exchanges = Alternera.TrafficRepo.all(query)
    exchanges_json = Enum.map(exchanges, &exchange_json/1)

    conn
    |> put_status(:ok)
    |> json(%{
      success: true,
      exchanges: exchanges_json,
      count: length(exchanges_json)
    })
  end

  # The exchanges of one trace: the rows that store it, and the one whose own
  # id it is. Bounded by the `since_seconds` window like every other filter.
  defp filter_trace(query, value) when value in [nil, ""], do: query

  defp filter_trace(query, value) do
    case TraceContext.from_input(value) do
      {:ok, trace_id} -> from e in query, where: e.trace_id == ^trace_id or e.id == ^trace_id
      :error -> from e in query, where: false
    end
  end

  # Full JSON projection of an exchange row. The system-test suite rebuilds
  # HttpExchange structs from this payload (SystemTestHelper.struct_from_map)
  # and asserts on recording metadata — every field it can reach must be here,
  # or the struct default (nil/false/0) silently fails the assertion.
  defp exchange_json(ex) do
    {request_body, request_binary_b64} = body_json(ex.request_text_body, ex.request_binary_body)

    {response_body, response_binary_b64} =
      body_json(ex.response_text_body, ex.response_binary_body)

    %{
      id: ex.id,
      tenant_id: ex.tenant_id,
      client_id: ex.client_id,
      method: ex.method,
      url: ex.url,
      # Where a pipeline sent the request, when that is not the client's URL
      # or Host (`Proxy.ForwardedTarget`); nil otherwise.
      forwarded_url: ex.forwarded_url,
      forwarded_host: ex.forwarded_host,
      # "pipeline" when a pipeline step answered instead of the upstream.
      answered_by: ex.answered_by,
      # What happened to the upstream, and whether On error ran.
      upstream: ex.upstream,
      on_error: ex.on_error,
      # The exchange whose pipeline's Request step made this call, if any.
      parent_exchange_id: ex.parent_exchange_id,
      # The trace as stored (nil: the row's own id is its trace), and as the
      # 32 hex a backend's logs show (`Proxy.TraceContext`).
      trace_id: ex.trace_id,
      # The tenant's correlation header's value, if the request had one.
      correlation_id: ex.correlation_id,
      effective_trace_id: ex |> TraceContext.effective() |> TraceContext.to_hex(),
      # What happened to the exchange (`Proxy.ExchangeMetadata`): the parts a
      # step wrote a secret into, how its bodies went, its test's kind.
      metadata: ex.metadata,
      # What a pipeline rewrote: the bodies, and the request / response
      # heads as they were before a step changed them. Nil when nothing
      # was rewritten. The pipeline system tests assert on these.
      rewritten_bodies: ex.rewritten_bodies,
      original_request: ex.original_request,
      original_response: ex.original_response,
      # How the exchange ended when the client did not get the whole
      # response (`Proxy.Termination`), and how much of it was delivered.
      termination: ex.termination,
      termination_reason: ex.termination_reason,
      termination_phase: ex.termination_phase,
      response_delivered_bytes: ex.response_delivered_bytes,
      response_advertised_bytes: ex.response_advertised_bytes,
      query_params: ex.query_params,
      # Use status_code from DB, return as 'status' for API
      status: ex.status_code,
      request_headers: ex.request_headers,
      response_headers: ex.response_headers,
      request_trailing_headers: ex.request_trailing_headers,
      response_trailing_headers: ex.response_trailing_headers,
      request_body: request_body,
      response_body: response_body,
      request_binary_body_base64: request_binary_b64,
      response_binary_body_base64: response_binary_b64,
      request_content_type: ex.request_content_type,
      response_content_type: ex.response_content_type,
      request_body_size: ex.request_body_size,
      response_body_size: ex.response_body_size,
      request_storage_type: ex.request_storage_type,
      response_storage_type: ex.response_storage_type,
      request_body_truncated: ex.request_is_truncated,
      response_body_truncated: ex.response_is_truncated,
      request_body_decompressed: ex.request_body_decompressed,
      response_body_decompressed: ex.response_body_decompressed,
      request_body_file_path: ex.request_body_file_path,
      response_body_file_path: ex.response_body_file_path,
      client_ip: ex.client_ip,
      # Derived from the row's own columns, as `HttpExchange`'s calculations
      # are: this projection reads the raw row through Ecto, where a
      # calculation is never loaded.
      user_agent: HttpExchange.user_agent(ex.request_headers),
      auth_method: ex.auth_method,
      auth_ip: ex.auth_ip,
      requested_at: ex.requested_at,
      responded_at: ex.responded_at,
      response_time_us: ex.response_time_us,
      first_byte_response_time_us: ex.first_byte_response_time_us,
      request_body_received_us: ex.request_body_received_us,
      retry_count: ex.retry_count,
      pipelines_applied: ex.applied_pipeline_ids not in [nil, []],
      applied_pipeline_ids: ex.applied_pipeline_ids,
      compiled_pipelines_version: ex.compiled_pipelines_version,
      pipeline_evaluation_time_us: ex.pipeline_evaluation_time_us,
      pipeline_evaluation_mode: ex.pipeline_evaluation_mode,
      test_matching_time_us: ex.test_matching_time_us,
      test_matching_mode: ex.test_matching_mode,
      test_executed: ex.executed_test_id != nil,
      executed_test_id: ex.executed_test_id,
      test_execution_id: ex.test_execution_id,
      test_assertion_failed: ex.test_assertion_failed,
      inbound_connection_id: ex.inbound_connection_id,
      outbound_connection_id: ex.outbound_connection_id,
      direction: ex.direction,
      reverse_site_id: ex.reverse_site_id,
      inserted_at: ex.created_at,
      client_protocol: ex.client_protocol,
      upstream_protocol: ex.upstream_protocol,
      protocol_negotiated: ex.protocol_negotiated,
      alpn_protocol: ex.alpn_protocol,
      http2_stream_id: ex.http2_stream_id,
      http2_multiplexed: ex.http2_multiplexed
    }
  end

  # Raw bytes must never reach Jason.encode — a non-UTF-8 body 500ed this
  # endpoint (Jason.EncodeError). Text ships verbatim; anything binary ships
  # as base64 in the *_binary_body_base64 field.
  defp body_json(text_body, binary_body) do
    text = if is_binary(text_body) and String.valid?(text_body), do: text_body

    binary =
      cond do
        is_binary(binary_body) -> Base.encode64(binary_body)
        is_binary(text_body) and is_nil(text) -> Base.encode64(text_body)
        true -> nil
      end

    {text, binary}
  end

  @doc """
  GET /api/test/exchanges/:id

  Get a specific exchange by ID.

  ## Response
  ```json
  {
    "success": true,
    "exchange": {...}
  }
  ```
  """
  def get_exchange(conn, %{"id" => id} = params) do
    # Same tenant resolution as list_exchanges.
    case resolve_exchange_tenant(conn, params) do
      {:ok, tenant_id} -> do_get_exchange(conn, id, tenant_id)
      {:error, reason} -> AuthorizeApiTenant.refuse(conn, reason, @envelope)
    end
  end

  defp do_get_exchange(conn, id, tenant_id) do
    case Alternera.TrafficRepo.get(HttpExchange, id) do
      %{tenant_id: ^tenant_id} = exchange ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, exchange: exchange_json(exchange)})

      _nil_or_other_tenant ->
        # Missing, or belongs to a different tenant — return 404 either way
        # to avoid leaking existence of other tenants' data
        conn
        |> put_status(:not_found)
        |> json(%{error: "Exchange not found"})
    end
  end

  # ============================================================================
  # Pipelines Endpoints
  # ============================================================================

  @doc """
  POST /api/test/pipelines/compile-and-activate

  Compile pipelines for a tenant and activate the compiled version.

  ## Request Body
  ```json
  {
    "tenant_id": "uuid",
    "compiler_options": {}  // optional
  }
  ```

  ## Response
  ```json
  {
    "success": true,
    "version": 1,
    "mode": "compiled"
  }
  ```
  """
  def compile_and_activate(conn, %{"tenant_id" => tenant_id} = params) do
    do_compile_and_activate(conn, tenant_id, params)
  end

  defp do_compile_and_activate(conn, tenant_id, params) do
    alias Alternera.Pipelines
    alias Alternera.Pipelines.CompilationSupervisor
    alias Alternera.Pipelines.Storage
    compiler_options = Map.get(params, "compiler_options", %{})

    # Use synchronous compilation so we can reliably get the version and activate it
    opts =
      [async: false] ++
        if(compiler_options == %{}, do: [], else: [compiler_options: compiler_options])

    case CompilationSupervisor.compile_tenant(tenant_id, opts) do
      :ok ->
        # Get the compilation status to find the version
        case Storage.get_compilation_status(tenant_id) do
          {:ok, status} ->
            version = status.module_version

            if version do
              # Activate the compiled version
              Storage.set_active_version(tenant_id, version)

              # Invalidate caches so the proxy picks up the compiled module
              Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)
              Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
              Pipelines.Engine.clear_cache(tenant_id)

              # Check the current evaluation mode
              mode = Pipelines.Evaluator.get_evaluation_mode(tenant_id, nil)

              mode_str =
                case mode do
                  {:compiled, _mod, ver} -> "compiled_v#{ver}"
                  :interpreted -> "interpreted"
                end

              json(conn, %{
                success: true,
                version: version,
                mode: mode_str
              })
            else
              Logger.error(
                "[TestController] Compilation succeeded but no version found for tenant #{tenant_id}"
              )

              conn
              |> put_status(:unprocessable_entity)
              |> json(%{error: "Compilation succeeded but no version found"})
            end

          {:error, error} ->
            Logger.error(
              "[TestController] Failed to get compilation status for tenant #{tenant_id}: #{inspect(error)}"
            )

            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Failed to get compilation status after compilation"})
        end

      {:error, error} ->
        Logger.error(
          "[TestController] Failed to compile pipelines for tenant #{tenant_id}: #{inspect(error)}"
        )

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Compilation failed", details: inspect(error)})
    end
  end

  @doc """
  POST /api/test/pipelines/deactivate-compiled

  Deactivate compiled mode and revert to interpreted mode.

  ## Request Body
  ```json
  {
    "tenant_id": "uuid"
  }
  ```
  """
  def deactivate_compiled(conn, %{"tenant_id" => tenant_id}) do
    alias Alternera.Pipelines
    alias Alternera.Pipelines.Storage
    Storage.set_active_version(tenant_id, nil)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
    Pipelines.Engine.clear_cache(tenant_id)

    json(conn, %{success: true, mode: "interpreted"})
  end

  @doc """
  GET /api/test/pipelines/evaluation-mode

  Get the current evaluation mode for a tenant.

  ## Query Parameters
  - tenant_id: The tenant UUID (required)

  ## Response
  ```json
  {
    "success": true,
    "mode": "interpreted" | "compiled_v1"
  }
  ```
  """
  def get_evaluation_mode(conn, %{"tenant_id" => tenant_id}) do
    alias Alternera.Pipelines

    mode = Pipelines.Evaluator.get_evaluation_mode(tenant_id, nil)

    mode_str =
      case mode do
        {:compiled, _mod, ver} -> "compiled_v#{ver}"
        :interpreted -> "interpreted"
      end

    json(conn, %{success: true, mode: mode_str})
  end

  @doc """
  GET /api/test/pipelines/compilation-status

  Get compilation status for a tenant.

  ## Query Parameters
  - tenant_id: The tenant UUID (required)

  ## Response
  ```json
  {
    "success": true,
    "status": {
      "latest_version": 1,
      "active_version": 1,
      "last_compiled_at": "...",
      "compilation_time_us": 123
    }
  }
  ```
  """
  def get_compilation_status(conn, %{"tenant_id" => tenant_id}) do
    alias Alternera.Pipelines.Storage

    case Storage.get_compilation_status(tenant_id) do
      {:ok, status} ->
        json(conn, %{
          success: true,
          status: %{
            latest_version: status.module_version,
            active_version: status.active_version,
            compiled_at: if(status.compiled_at, do: DateTime.to_iso8601(status.compiled_at)),
            compilation_time_us: status.compilation_time_us
          }
        })

      {:error, error} ->
        Logger.error(
          "[TestController] Failed to get compilation status for #{tenant_id}: #{inspect(error)}"
        )

        conn
        |> put_status(:not_found)
        |> json(%{error: "Compilation status not found"})
    end
  end

  @doc """
  GET /api/test/pipelines/engine-stats

  Get routing engine statistics (cache hits/misses, etc).

  ## Response
  ```json
  {
    "success": true,
    "stats": {...}
  }
  ```
  """
  def get_engine_stats(conn, _params) do
    alias Alternera.Pipelines

    stats = Pipelines.Engine.get_stats()
    json(conn, %{success: true, stats: stats})
  end

  # ============================================================================
  # Auth & Rate Limiting Endpoints
  # ============================================================================

  @doc """
  POST /api/test/auth/clear-rate-limit

  Clear authentication rate limit for a specific IP address.

  Judged installation-wide: `tenant_admin` in the key's own tenant, or the
  licensed super-admin bypass. `AuthRateLimiter` is keyed on client address,
  so the block this lifts is not tenant state and is not the caller's to lift
  on a role its tenant did not grant — the same reasoning that keeps
  `SystemController.reset_rate_limits/2` away from the table entirely. The
  bar is the one `force-refresh-ip-cache` uses, so the two ways to clear an
  address's block cost the same.

  ## Request Body
  ```json
  {
    "ip": "127.0.0.99"
  }
  ```
  """
  def clear_auth_rate_limit(conn, %{"ip" => ip}) when is_binary(ip) do
    alias Alternera.Proxy.AuthRateLimiter

    AuthRateLimiter.clear(ip)
    json(conn, %{success: true, message: "Auth rate limit cleared for #{ip}"})
  end

  def clear_auth_rate_limit(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing required parameter: ip"})
  end

  @doc """
  POST /api/test/auth/invalidate-client-cache

  Drop cached authentication decisions so the next request re-reads the
  database.

  ## Request Body
  ```json
  {
    "client_id": "uuid"  // optional - if omitted, invalidates every user
  }
  ```

  With `client_id`, that user's cached basic-auth decisions are dropped and
  their IP allowlist entries are re-resolved from the database. Without it,
  every cached basic-auth decision is dropped and the whole IP cache is
  reloaded.

  The IP cache is reloaded rather than emptied because an empty IP cache is not
  a neutral state: the refresh path refuses to reload while its `:last_refresh`
  marker is fresh, so emptied entries would refuse — and then rate-limit block
  — their clients until the cache TTL expired. See
  `Alternera.Proxy.Authenticator.refresh_ip_cache/0`.
  """
  def invalidate_client_cache(conn, params) do
    alias Alternera.Proxy.Authenticator

    case params["client_id"] do
      nil ->
        with :ok <- Authenticator.clear_auth_cache(),
             :ok <- Authenticator.refresh_ip_cache() do
          json(conn, %{success: true, message: "All client caches invalidated"})
        else
          {:error, reason} ->
            Logger.error("[TestController] Auth cache tables not available: #{inspect(reason)}")

            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "Auth cache tables not available"})
        end

      client_id when is_binary(client_id) ->
        Authenticator.invalidate_client_cache(client_id)
        json(conn, %{success: true, message: "Client cache invalidated"})

      other ->
        # A bad parameter type is the caller's mistake, not an operational
        # failure: warning, like the invalid-tenant_id path above. Logger.error
        # below is for the exception case.
        Logger.warning("[TestController] Invalid client_id: #{inspect(other)}")

        conn
        |> put_status(:bad_request)
        |> json(%{error: "client_id must be a string"})
    end
  rescue
    e ->
      Logger.error("[TestController] Failed to invalidate client cache: #{inspect(e)}")

      conn
      |> put_status(:internal_server_error)
      |> json(%{error: "Failed to invalidate client cache"})
  end

  @doc """
  POST /api/test/auth/force-refresh-ip-cache

  Reset the IP authentication cache, and optionally reload one address's entry
  from the database straight away.

  The reset is installation-wide: every cached entry and both refresh markers
  go, so the next IP lookup reloads all of them — as a cold start, which also
  clears the per-IP auth rate limits (`Authenticator.clear_ip_cache/0`).

  With `ip_address`, that address's entry is reloaded before the call returns,
  so an allowlist row written moments ago is recognised without waiting for a
  lookup to miss. `Authenticator` builds the entry from the committed row; this
  endpoint never assembles one itself, which is how its own copy of the tuple
  came to be four fields short of what `Authenticator` stores — seeding an
  address made every later lookup for it crash. `client_id` and `tenant_id`
  are checked against the row the database actually holds; a mismatch, or an
  address with no active allowlist row, answers 422.

  With `tenant_id` the call needs an effective `tenant_admin` role in that
  tenant. Naming no tenant does not make the call smaller — the reset is
  installation-wide either way — so it is judged installation-wide instead:
  `tenant_admin` in the key's own tenant, or the licensed super-admin bypass.
  Waving it through, as the other tenant-less routes here are, would have let
  a `log_viewer` key in any one tenant clear every tenant's cached entries and
  the failed-auth counters with them.

  ## Request Body
  ```json
  {
    "ip_address": "127.0.0.3",     // optional - reload this address now
    "client_id": "uuid",        // optional - the owner it must resolve to
    "tenant_id": "uuid"             // optional - the tenant it must belong to
  }
  ```
  """
  def force_refresh_ip_cache(conn, params) do
    alias Alternera.Proxy.Authenticator

    case Authenticator.clear_ip_cache() do
      :ok ->
        reload_seeded_ip(
          conn,
          params["ip_address"],
          params["client_id"],
          params["tenant_id"]
        )

      {:error, :no_ip_cache} ->
        Logger.error("[TestController] IP cache table not available")

        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "IP cache table not available"})
    end
  end

  defp reload_seeded_ip(conn, nil, _expected_user_id, _expected_tenant_id) do
    json(conn, %{success: true, message: "IP cache cleared"})
  end

  defp reload_seeded_ip(conn, ip_address, expected_user_id, expected_tenant_id) do
    alias Alternera.Proxy.Authenticator

    case Authenticator.reload_ip_entry(ip_address) do
      {:ok, client_id, tenant_id} ->
        cond do
          expected_user_id && expected_user_id != client_id ->
            seed_mismatch(conn, ip_address, "client", expected_user_id, client_id)

          expected_tenant_id && expected_tenant_id != tenant_id ->
            seed_mismatch(conn, ip_address, "tenant", expected_tenant_id, tenant_id)

          true ->
            json(conn, %{
              success: true,
              message: "IP cache refreshed",
              ip_address: ip_address,
              client_id: client_id,
              tenant_id: tenant_id
            })
        end

      {:error, :not_allowlisted} ->
        Logger.warning(
          "[TestController] Cannot seed #{ip_address}: no active IP allowlist row for an " <>
            "active client with the :ip auth method in an enabled tenant"
        )

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "No active IP allowlist row for #{ip_address}"})

      {:error, reason} ->
        Logger.error("[TestController] Failed to reload IP cache entry: #{inspect(reason)}")

        conn
        |> put_status(:internal_server_error)
        |> json(%{error: "Failed to refresh IP cache"})
    end
  end

  defp seed_mismatch(conn, ip_address, field, expected, actual) do
    Logger.warning(
      "[TestController] Cannot seed #{ip_address}: caller expected #{field} #{expected}, " <>
        "the database names #{actual}"
    )

    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: "#{ip_address} is allowlisted for #{field} #{actual}, not #{expected}"
    })
  end

  @doc """
  POST /api/test/rate-limiting/pause

  Pause rate limiting for a tenant/traffic type.

  ## Request Body
  ```json
  {
    "tenant_id": "uuid",
    "traffic_type": "http" | "websocket"
  }
  ```
  """
  def pause_rate_limiting(conn, %{"tenant_id" => tenant_id, "traffic_type" => traffic_type_str}) do
    alias Alternera.RateLimiting.RateLimitChecker

    traffic_type = parse_traffic_type(traffic_type_str)

    if traffic_type do
      RateLimitChecker.manual_pause(tenant_id, traffic_type, nil)
      json(conn, %{success: true, message: "Rate limiting paused"})
    else
      conn
      |> put_status(:bad_request)
      |> json(%{error: "Invalid traffic_type. Must be 'http' or 'websocket'"})
    end
  end

  def pause_rate_limiting(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing required parameters: tenant_id, traffic_type"})
  end

  @doc """
  POST /api/test/rate-limiting/resume

  Resume rate limiting for a tenant/traffic type.

  ## Request Body
  ```json
  {
    "tenant_id": "uuid",
    "traffic_type": "http" | "websocket"
  }
  ```
  """
  def resume_rate_limiting(conn, %{"tenant_id" => tenant_id, "traffic_type" => traffic_type_str}) do
    alias Alternera.RateLimiting.RateLimitChecker

    traffic_type = parse_traffic_type(traffic_type_str)

    if traffic_type do
      RateLimitChecker.manual_resume(tenant_id, traffic_type, nil)
      json(conn, %{success: true, message: "Rate limiting resumed"})
    else
      conn
      |> put_status(:bad_request)
      |> json(%{error: "Invalid traffic_type. Must be 'http' or 'websocket'"})
    end
  end

  def resume_rate_limiting(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing required parameters: tenant_id, traffic_type"})
  end

  @doc """
  GET /api/test/rate-limiting/stats

  Get current rate limit stats for a tenant/traffic type.

  ## Query Parameters
  - tenant_id: The tenant UUID (required)
  - traffic_type: "http" or "websocket" (required)

  ## Response
  ```json
  {
    "success": true,
    "stats": {...}
  }
  ```
  """
  def get_rate_limit_stats(conn, %{"tenant_id" => tenant_id, "traffic_type" => traffic_type_str}) do
    alias Alternera.RateLimiting.RateLimitChecker

    traffic_type = parse_traffic_type(traffic_type_str)

    if traffic_type do
      stats = RateLimitChecker.get_current_stats(tenant_id, traffic_type)
      json(conn, %{success: true, stats: stats})
    else
      conn
      |> put_status(:bad_request)
      |> json(%{error: "Invalid traffic_type. Must be 'http' or 'websocket'"})
    end
  end

  def get_rate_limit_stats(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing required parameters: tenant_id, traffic_type"})
  end

  # ============================================================================
  # Other Endpoints
  # ============================================================================

  @doc """
  POST /api/test/passthrough-stats/flush

  Flush passthrough stats collector to database.
  """
  def flush_passthrough_stats(conn, _params) do
    alias Alternera.Proxy.PassthroughStatsCollector

    case PassthroughStatsCollector.flush_to_database() do
      :ok ->
        json(conn, %{success: true, message: "Passthrough stats flushed"})

      {:error, error} ->
        Logger.error("[TestController] Failed to flush passthrough stats: #{inspect(error)}")

        conn
        |> put_status(:internal_server_error)
        |> json(%{error: "Failed to flush passthrough stats"})
    end
  end

  @doc """
  GET /api/test/pipeline-executions

  List pipeline executions for a tenant, optionally filtered by pipeline.

  ## Query Parameters
  - tenant_id: The tenant UUID (required)
  - pipeline_id: Filter by pipeline UUID (optional)
  - limit: Max results (default: 100, max: 500)

  ## Response
  ```json
  {
    "success": true,
    "executions": [...],
    "count": 10
  }
  ```
  """
  def list_pipeline_executions(conn, %{"tenant_id" => tenant_id} = params) do
    alias Alternera.Pipelines.PipelineExecution
    require Ash.Query

    pipeline_id = params["pipeline_id"]
    limit = min(parse_int(params["limit"], 100), 500)
    # Bound the scan via the indexed `inserted_at` so we don't full-scan all
    # weekly partitions as the table grows. Mirrors the `since_seconds`
    # parameter on `list_exchanges`.
    since_seconds = parse_int(params["since_seconds"], 300)
    cutoff = DateTime.from_unix!(System.os_time(:second) - since_seconds)

    query =
      if pipeline_id do
        PipelineExecution
        |> Ash.Query.for_read(:by_pipeline, %{pipeline_id: pipeline_id})
      else
        PipelineExecution
        |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
      end

    query =
      query
      |> Ash.Query.filter(inserted_at >= ^cutoff)
      |> Ash.Query.limit(limit)

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, executions} ->
        executions_json =
          Enum.map(executions, fn ex ->
            %{
              id: ex.id,
              tenant_id: ex.tenant_id,
              pipeline_id: ex.pipeline_id,
              exchange_id: ex.exchange_id,
              request_id: ex.request_id,
              success: ex.success,
              execution_time_us: ex.execution_time_us,
              method: ex.method,
              original_url: ex.original_url,
              transformed_url: ex.transformed_url,
              conditions_matched: ex.conditions_matched,
              summary: ex.summary,
              error_message: ex.error_message,
              inserted_at: ex.inserted_at
            }
          end)

        json(conn, %{
          success: true,
          executions: executions_json,
          count: length(executions_json)
        })

      {:error, error} ->
        Logger.error(
          "[TestController] Failed to list pipeline executions for #{tenant_id}: #{inspect(error)}"
        )

        conn
        |> put_status(:internal_server_error)
        |> json(%{error: "Failed to list pipeline executions"})
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Safe integer parsing - returns default on invalid input instead of raising
  defp parse_int(nil, default), do: default

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> default
    end
  end

  defp parse_int(_, default), do: default

  # Parse traffic type string to atom, only allowing known values
  defp parse_traffic_type("http"), do: :http
  defp parse_traffic_type("websocket"), do: :websocket
  defp parse_traffic_type(_), do: nil
end
