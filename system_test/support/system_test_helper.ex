defmodule Alternera.SystemTest.SystemTestHelper do
  @moduledoc """
  Helper functions for system tests. Provides utilities for creating
  test data (tenants, users, clients) and cleaning up after tests.
  All test data is created with specific prefixes to ensure easy identification
  and cleanup without affecting production data.
  """

  require Logger
  require Ash.Query
  alias Alternera.Accounts
  alias Alternera.Accounts.{Client, ProxyIpAddress, Tenant, User, UserTenantMembership}
  alias Alternera.Partition.Manager, as: PartitionManager
  alias Alternera.Partition.Naming, as: PartitionNaming
  alias Alternera.Pipelines.Flow
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SystemTest.RequestHeaders
  alias Alternera.SystemTest.TestIdentity
  alias Alternera.SystemTest.TrafficBound

  @test_prefix "test_"
  # @proxy_base_url "http://127.0.0.1:8888" # Unused - kept for reference
  @echo_base_url "http://localhost:9999"

  # Environment variable support for remote testing
  @phoenix_host System.get_env("PHOENIX_HOST", "127.0.0.1")
  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  # Phase 4: Test API key for exchange queries
  @test_api_key System.get_env("TEST_API_KEY")

  # Delegates to the shared module so both system_test_helper and
  # protocol_request_helper produce the same header set.
  # See RequestHeaders for the full list.
  defp get_test_headers, do: RequestHeaders.headers()

  # Query exchanges via API instead of direct database access.
  # Returns list of exchanges matching the filters.
  # `since_seconds` bounds the server-side scan via the indexed `requested_at`
  # column so the controller doesn't full-scan every weekly partition for the
  # JSONB `x-test-request-id` filter.
  defp api_get_exchanges(tenant_id, test_id, since_seconds) do
    # Use API if TEST_API_KEY is set, otherwise fall back to database
    if @test_api_key do
      api_base_url = System.get_env("API_BASE_URL", "http://#{@phoenix_host}:#{@phoenix_port}")

      url =
        "#{api_base_url}/api/test/exchanges?tenant_id=#{tenant_id}&test_id=#{URI.encode(test_id)}" <>
          "&limit=50&since_seconds=#{since_seconds}"

      headers = [
        {"Authorization", "Bearer #{@test_api_key}"},
        {"Accept", "application/json"}
      ]

      case Req.get(url, headers: headers) do
        {:ok, %{status: 200, body: %{"success" => true, "exchanges" => exchanges}}} ->
          # Convert JSON exchanges to structs compatible with database format
          # Tests expect to access fields via dot notation, so we use struct_from_map
          Enum.map(exchanges, fn ex ->
            struct_from_map(ex)
          end)

        {:error, reason} ->
          Logger.warning(
            "API exchange query failed: #{inspect(reason)}, falling back to database"
          )

          # Fall back to database
          database_get_exchanges(tenant_id, test_id, since_seconds)

        other ->
          Logger.warning("Unexpected API response: #{inspect(other)}, falling back to database")
          database_get_exchanges(tenant_id, test_id, since_seconds)
      end
    else
      # No API key, use database
      database_get_exchanges(tenant_id, test_id, since_seconds)
    end
  end

  # Convert API response map to a struct-like map that supports dot notation
  # This makes API responses compatible with tests that expect Ash structs
  # (complexity is inherent to the flat field mapping with `||` defaults)
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp struct_from_map(ex) do
    # The termination atoms below go through String.to_existing_atom/1, and
    # they only exist once the module whose constraints name them is loaded.
    Code.ensure_loaded!(Alternera.Proxy.HttpExchange)

    struct(Alternera.Proxy.HttpExchange,
      id: ex["id"],
      tenant_id: ex["tenant_id"],
      client_id: Map.get(ex, "client_id"),
      method: ex["method"],
      url: ex["url"],
      forwarded_url: ex["forwarded_url"],
      forwarded_host: ex["forwarded_host"],
      answered_by: ex["answered_by"],
      # API uses 'status', DB uses 'status_code'
      status_code: ex["status"],
      request_headers: ex["request_headers"] || %{},
      response_headers: ex["response_headers"] || %{},
      request_trailing_headers: ex["request_trailing_headers"] || %{},
      response_trailing_headers: ex["response_trailing_headers"] || %{},
      request_text_body: Map.get(ex, "request_body"),
      response_text_body: Map.get(ex, "response_body"),
      request_binary_body: decode_base64(ex["request_binary_body_base64"]),
      response_binary_body: decode_base64(ex["response_binary_body_base64"]),
      request_content_type: ex["request_content_type"],
      response_content_type: ex["response_content_type"],
      request_body_size: ex["request_body_size"] || 0,
      response_body_size: ex["response_body_size"] || 0,
      request_storage_type: parse_atom(ex["request_storage_type"]),
      response_storage_type: parse_atom(ex["response_storage_type"]),
      request_is_truncated: ex["request_body_truncated"] || false,
      response_is_truncated: ex["response_body_truncated"] || false,
      request_body_decompressed: ex["request_body_decompressed"] || false,
      response_body_decompressed: ex["response_body_decompressed"] || false,
      request_body_file_path: ex["request_body_file_path"],
      response_body_file_path: ex["response_body_file_path"],
      client_ip: ex["client_ip"],
      user_agent: ex["user_agent"],
      auth_method: ex["auth_method"],
      auth_ip: ex["auth_ip"],
      requested_at: parse_datetime(ex["requested_at"]),
      responded_at: parse_datetime(ex["responded_at"]),
      response_time_us: ex["response_time_us"],
      first_byte_response_time_us: ex["first_byte_response_time_us"],
      request_body_received_us: ex["request_body_received_us"],
      retry_count: ex["retry_count"] || 0,
      pipelines_applied: ex["pipelines_applied"] || false,
      applied_pipeline_ids: ex["applied_pipeline_ids"] || [],
      compiled_pipelines_version: ex["compiled_pipelines_version"],
      pipeline_evaluation_time_us: ex["pipeline_evaluation_time_us"],
      # "pipeline" when a pipeline answered the exchange (Respond, On error).
      answered_by: ex["answered_by"],
      original_request: ex["original_request"],
      original_response: ex["original_response"],
      # String-keyed, as stored (`Proxy.ExchangeMetadata.facts/1`).
      metadata: ex["metadata"] || %{},
      rewritten_bodies: ex["rewritten_bodies"],
      termination: parse_atom(ex["termination"]),
      termination_reason: parse_atom(ex["termination_reason"]),
      termination_phase: parse_atom(ex["termination_phase"]),
      response_delivered_bytes: ex["response_delivered_bytes"],
      response_advertised_bytes: ex["response_advertised_bytes"],
      test_executed: ex["test_executed"] || false,
      executed_test_id: ex["executed_test_id"],
      test_execution_id: ex["test_execution_id"],
      test_assertion_failed: ex["test_assertion_failed"] || false,
      inbound_connection_id: ex["inbound_connection_id"],
      outbound_connection_id: ex["outbound_connection_id"],
      direction: parse_atom(ex["direction"]),
      reverse_site_id: ex["reverse_site_id"],
      # Prefer the recorded (redacted) query_params; deriving from the URL is
      # only a fallback for servers that predate the field in the API JSON —
      # the derived params are raw, so redaction assertions need the real ones.
      query_params: ex["query_params"] || derive_query_params(ex["url"]),
      pipeline_evaluation_mode: parse_atom(ex["pipeline_evaluation_mode"]),
      inserted_at: parse_datetime(ex["inserted_at"]),
      client_protocol: ex["client_protocol"],
      upstream_protocol: ex["upstream_protocol"],
      protocol_negotiated: ex["protocol_negotiated"],
      alpn_protocol: ex["alpn_protocol"],
      http2_stream_id: ex["http2_stream_id"],
      http2_multiplexed: ex["http2_multiplexed"],
      # What happened to the upstream, whether On error ran, and the trace
      # the exchange belongs to (`TestController.exchange_json/1`).
      upstream: ex["upstream"],
      on_error: ex["on_error"],
      parent_exchange_id: ex["parent_exchange_id"],
      trace_id: ex["trace_id"],
      test_matching_time_us: ex["test_matching_time_us"],
      test_matching_mode: parse_atom(ex["test_matching_mode"])
    )
  end

  defp decode_base64(nil), do: nil
  defp decode_base64(b64) when is_binary(b64), do: Base.decode64!(b64)

  defp derive_query_params(url) when is_binary(url) do
    case URI.parse(url).query do
      nil -> %{}
      query -> URI.decode_query(query)
    end
  end

  defp derive_query_params(_url), do: %{}

  defp parse_datetime(nil), do: nil
  defp parse_datetime(dt) when is_binary(dt), do: DateTime.from_iso8601(dt) |> elem(1)
  defp parse_datetime(dt), do: dt

  defp parse_atom(nil), do: nil
  defp parse_atom(val) when is_atom(val), do: val

  defp parse_atom("interpreted"), do: :interpreted
  defp parse_atom("compiled"), do: :compiled
  defp parse_atom("interpreted_cached"), do: :interpreted_cached
  defp parse_atom("no_host_pipelines"), do: :no_host_pipelines
  # Storage types + direction need explicit clauses: to_existing_atom fails
  # when nothing in this VM has loaded the module that defines the atom yet
  # (struct/2's args are evaluated before struct/2 loads HttpExchange).
  defp parse_atom("inline_text"), do: :inline_text
  defp parse_atom("inline_binary"), do: :inline_binary
  defp parse_atom("file"), do: :file
  defp parse_atom("capture_failed"), do: :capture_failed
  defp parse_atom("forward"), do: :forward
  defp parse_atom("reverse"), do: :reverse
  defp parse_atom(val) when is_binary(val), do: String.to_existing_atom(val)

  # Query exchanges via direct database access (fallback).
  defp database_get_exchanges(tenant_id, test_id, since_seconds) do
    # DateTime.add/4 needs a tz database; use a Unix-second computation that
    # only depends on the standard UTC handling.
    cutoff = DateTime.from_unix!(System.os_time(:second) - since_seconds)

    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(requested_at >= ^cutoff)
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(50)
         |> Ash.Query.load([:pipelines_applied, :test_executed, :user_agent])
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, exchanges} ->
        exchanges
        |> Enum.filter(fn ex ->
          headers = ex.request_headers || %{}
          header_value = Map.get(headers, "x-test-request-id", "")
          # Handle both single value and comma-separated multi-value headers
          String.contains?(header_value, test_id)
        end)

      _ ->
        []
    end
  end

  # Resource tracking for cleanup
  defmodule ResourceTracker do
    @moduledoc false
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{tenants: [], clients: [], api_keys: []} end,
        name: __MODULE__
      )
    end

    def track_tenant(tenant_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :tenants, [tenant_id], &[tenant_id | &1])
      end)
    end

    def track_client(client_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :clients, [client_id], &[client_id | &1])
      end)
    end

    def track_api_key(api_key_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :api_keys, [api_key_id], &[api_key_id | &1])
      end)
    end

    def get_all do
      Agent.get(__MODULE__, & &1)
    end

    def clear do
      Agent.update(__MODULE__, fn _ ->
        %{tenants: [], clients: [], api_keys: []}
      end)
    end
  end

  # Pre-configured system test tenants (persistent, not created per-test)
  # Run `mix run system_test/setup_tenants.exs` to create these
  @system_test_tenant_id "b2512db0-3bef-42ec-a13f-02925c297063"
  @system_test_client_id "f2ffa6b7-4d2a-451c-861b-5e8c7f30c10e"
  @system_test_2_tenant_id "c3623ec1-4cf0-53fd-b24a-13a36d3a8174"
  @system_test_2_client_id "a3aab7c8-5e3b-562d-972c-6f9d8a41d21f"

  @doc """
  Get the pre-configured system test tenant ("System Test").
  This tenant is persistent and has IP auth configured for 127.0.0.3.
  Use this instead of create_test_tenant for system tests.
  """
  def get_system_test_tenant do
    case Tenant
         |> Ash.Query.filter(id == ^@system_test_tenant_id)
         |> Ash.read_one(authorize?: false) do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.debug("Using existing system test tenant: #{tenant.name}")
        tenant

      _ ->
        raise "System test tenant not found! Run: mix run system_test/setup_tenants.exs"
    end
  end

  @doc """
  Get the pre-configured second system test tenant ("System Test 2").
  This tenant is persistent and has IP auth configured for 127.0.0.5.
  Use for multitenancy isolation tests.
  """
  def get_system_test_tenant_2 do
    case Tenant
         |> Ash.Query.filter(id == ^@system_test_2_tenant_id)
         |> Ash.read_one(authorize?: false) do
      {:ok, tenant} when not is_nil(tenant) ->
        Logger.debug("Using existing system test tenant 2: #{tenant.name}")
        tenant

      _ ->
        raise "System test tenant 2 not found! Run: mix run system_test/setup_tenants.exs"
    end
  end

  @doc """
  Get the pre-configured system test client.
  """
  def get_system_test_client do
    case Client
         |> Ash.Query.filter(id == ^@system_test_client_id)
         |> Ash.read_one(authorize?: false) do
      {:ok, client} when not is_nil(client) ->
        Logger.debug("Using existing system test client: #{client.display_name}")
        ensure_test_control_headers(client)

      _ ->
        raise "System test client not found! Run: mix run system_test/setup_tenants.exs"
    end
  end

  @doc """
  Get the pre-configured second system test client.
  """
  def get_system_test_client_2 do
    case Client
         |> Ash.Query.filter(id == ^@system_test_2_client_id)
         |> Ash.read_one(authorize?: false) do
      {:ok, client} when not is_nil(client) ->
        Logger.debug("Using existing system test client 2: #{client.display_name}")
        ensure_test_control_headers(client)

      _ ->
        raise "System test client 2 not found! Run: mix run system_test/setup_tenants.exs"
    end
  end

  @doc """
  Opts both system test clients in to the test-control headers, for a
  database that was seeded before the flag existed.

  Called by the bootstrap before any test of a file runs. The getters above
  converge the flag as well, but only for a suite that asks for the
  client: one that just sends the headers found a user that was not opted in
  and created nothing. A user that does not exist is left to the getters,
  which say how to create it.
  """
  def opt_in_system_test_clients do
    for id <- [@system_test_client_id, @system_test_2_client_id] do
      case Client |> Ash.Query.filter(id == ^id) |> Ash.read_one(authorize?: false) do
        {:ok, %Client{} = client} ->
          ensure_test_control_headers(client)

        {:ok, nil} ->
          :ok

        {:error, error} ->
          Logger.warning(
            "[SystemTest] Could not read system test client #{id} to opt it in to " <>
              "the test-control headers: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  # The auto-mock suites send the ALTERNERA-TEST-* headers as these
  # users, and a client has to be opted in to those. setup_tenants.exs
  # sets the flag; this converges a database that was seeded before it
  # existed, so the suites do not depend on the setup script being re-run.
  defp ensure_test_control_headers(%{test_control_headers: true} = client), do: client

  defp ensure_test_control_headers(client) do
    Logger.info("Enabling test-control headers for system test client #{client.id}")
    Ash.Seed.update!(client, %{test_control_headers: true})
  end

  # File path for persisting API key (not tracked by git)
  # Use a function to get the path at runtime (cwd can change)
  defp api_key_file do
    Path.join(File.cwd!(), ".system_test_api_key")
  end

  @doc """
  Get the API key for the system test tenant.
  Returns the raw API key string that can be used in Bearer authentication.

  Sources, in order:
  1. `TEST_API_KEY` env var — how Observatory (027) passes the target's key;
     the release runner bundle deliberately ships no key file.
  2. The `.system_test_api_key` file in the project root (dev convenience,
     not tracked by git).

  Raises with instructions when neither is available.
  """
  def get_system_test_api_key do
    # Check if we have a cached API key in the process dictionary
    case Process.get(:system_test_api_key) do
      nil ->
        api_key =
          case System.get_env("TEST_API_KEY") do
            key when is_binary(key) and key != "" -> key
            _ -> load_api_key_from_file()
          end

        Process.put(:system_test_api_key, api_key)
        api_key

      api_key ->
        api_key
    end
  end

  @doc """
  Returns the API key scoped to the SECOND system-test tenant.

  An API key carries a single `tenant_id`, so the primary key is correctly
  refused (403) when it targets tenant 2 — the isolation tests configure both
  tenants and therefore need both keys. Deliberately two scoped keys rather
  than one privileged key spanning both: a `super_admin` key would give the
  harness installation-wide reach, which is exactly the ambient privilege the
  `/api/system/*` tenant check was added to remove.

  Raises when the key is unavailable. Callers that must tolerate an
  unconfigured second tenant use `fetch_system_test_api_key_2/0` instead.
  """
  def get_system_test_api_key_2 do
    case fetch_system_test_api_key_2() do
      {:ok, api_key} -> api_key
      :error -> raise_api_key_2_missing_error()
    end
  end

  @doc """
  Looks up the second tenant's API key, returning `:error` when it is absent.

  Sources, in order, mirroring `get_system_test_api_key/0`:
  1. `TEST_API_KEY_2` env var — how Observatory passes the target's second key.
  2. The `.system_test_2_api_key` file in the project root.

  The second tenant is genuinely optional: a target that never runs the
  isolation tests has no reason to configure one, and every suite's bootstrap
  resets both tenants, so a hard failure here would take down the whole run
  rather than the handful of tests that actually need the key.
  """
  def fetch_system_test_api_key_2 do
    case Process.get(:system_test_2_api_key) do
      nil ->
        result =
          case System.get_env("TEST_API_KEY_2") do
            key when is_binary(key) and key != "" -> {:ok, key}
            _ -> read_api_key_2_file()
          end

        Process.put(:system_test_2_api_key, result)
        result

      cached ->
        cached
    end
  end

  defp api_key_2_file, do: Path.join(File.cwd!(), ".system_test_2_api_key")

  defp read_api_key_2_file do
    case File.read(api_key_2_file()) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> :error
          api_key -> {:ok, api_key}
        end

      {:error, :enoent} ->
        :error

      {:error, reason} ->
        raise "Failed to read API key file #{api_key_2_file()}: #{inspect(reason)}"
    end
  end

  defp raise_api_key_2_missing_error do
    raise """
    Second system test API key not found!

    The isolation tests configure BOTH system-test tenants, and an API key is
    scoped to one tenant — so tenant 2 needs its own key.

    Fix: run `mix run system_test/setup_tenants.exs`, which mints it and writes
    it to .system_test_2_api_key.

    For a scheduled run, set the target's "System Tenant 2 ID" and
    "System API Key 2" in the Observatory target form; they arrive as
    TEST_TENANT_2_ID / TEST_API_KEY_2.
    """
  end

  defp load_api_key_from_file do
    case File.read(api_key_file()) do
      {:ok, content} ->
        api_key = String.trim(content)

        if String.length(api_key) > 0 do
          Logger.debug("Loaded API key from file")
          api_key
        else
          raise_api_key_missing_error()
        end

      {:error, :enoent} ->
        raise_api_key_missing_error()

      {:error, reason} ->
        raise "Failed to read API key file #{api_key_file()}: #{inspect(reason)}"
    end
  end

  defp raise_api_key_missing_error do
    raise """
    System test API key not found!

    Please create an API key through the UI for the system test tenant:
    1. Log in to the application
    2. Go to the system_test_tenant settings
    3. Create a new API key
    4. Save the API key (e.g., apikey_xxx...) to the file: .system_test_api_key

    The file should contain only the API key token, nothing else.
    """
  end

  # File path for persisting Load Test API key (not tracked by git)
  defp load_test_api_key_file do
    Path.join(File.cwd!(), ".load_test_api_key")
  end

  @doc """
  Get the API key for the load test tenant.
  Returns the raw API key string that can be used in Bearer authentication.

  Checks in order:
  1. Process dictionary cache
  2. TEST_API_KEY environment variable (backward compatible)
  3. .load_test_api_key file in project root

  Raises an error if no API key is found.
  """
  def get_load_test_api_key do
    case Process.get(:load_test_api_key) do
      nil ->
        api_key = load_load_test_api_key()
        Process.put(:load_test_api_key, api_key)
        api_key

      api_key ->
        api_key
    end
  end

  defp load_load_test_api_key do
    # First check TEST_API_KEY env var (backward compatible)
    case System.get_env("TEST_API_KEY") do
      key when is_binary(key) and key != "" ->
        Logger.debug("Loaded load test API key from TEST_API_KEY env var")
        key

      _ ->
        # Fall back to .load_test_api_key file
        case File.read(load_test_api_key_file()) do
          {:ok, content} ->
            api_key = String.trim(content)

            if String.length(api_key) > 0 do
              Logger.debug("Loaded load test API key from file")
              api_key
            else
              raise_load_test_api_key_missing_error()
            end

          {:error, :enoent} ->
            raise_load_test_api_key_missing_error()

          {:error, reason} ->
            raise "Failed to read load test API key file #{load_test_api_key_file()}: #{inspect(reason)}"
        end
    end
  end

  defp raise_load_test_api_key_missing_error do
    raise """
    Load test API key not found!

    Please provide an API key for the load test tenant via one of:
    1. Set the TEST_API_KEY environment variable
    2. Save the API key to: .load_test_api_key

    To create an API key:
    1. Log in to the application
    2. Switch to the "Load Test" tenant
    3. Create a new API key
    4. Save the API key (e.g., apikey_xxx...) to .load_test_api_key

    The file should contain only the API key token, nothing else.
    """
  end

  @doc """
  Get the tenant_admin API key for the system test tenant.
  Reads from .system_test_api_key_tenant_admin (created by setup_tenants.exs).
  """
  def get_tenant_admin_api_key do
    case Process.get(:tenant_admin_api_key) do
      nil ->
        api_key = load_role_api_key(:tenant_admin, ".system_test_api_key_tenant_admin")
        Process.put(:tenant_admin_api_key, api_key)
        api_key

      api_key ->
        api_key
    end
  end

  @doc """
  Get the developer API key for the system test tenant.
  Reads from .system_test_api_key_developer (created by setup_tenants.exs).
  """
  def get_developer_api_key do
    case Process.get(:developer_api_key) do
      nil ->
        api_key = load_role_api_key(:developer, ".system_test_api_key_developer")
        Process.put(:developer_api_key, api_key)
        api_key

      api_key ->
        api_key
    end
  end

  @doc """
  Get the log_viewer API key for the system test tenant.
  Reads from .system_test_api_key_log_viewer (created by setup_tenants.exs).
  """
  def get_log_viewer_api_key do
    case Process.get(:log_viewer_api_key) do
      nil ->
        api_key = load_role_api_key(:log_viewer, ".system_test_api_key_log_viewer")
        Process.put(:log_viewer_api_key, api_key)
        api_key

      api_key ->
        api_key
    end
  end

  @doc """
  Get the revoked (disabled) API key for the system test tenant.
  Reads from .system_test_api_key_revoked (created by setup_tenants.exs).
  Note: this key is always recreated by setup, so Process caching is not used.
  """
  def get_revoked_api_key do
    load_role_api_key(:revoked, ".system_test_api_key_revoked")
  end

  @doc """
  Get the expired API key for the system test tenant.
  Reads from .system_test_api_key_expired (created by setup_tenants.exs).
  Note: this key is always recreated by setup, so Process caching is not used.
  """
  def get_expired_api_key do
    load_role_api_key(:expired, ".system_test_api_key_expired")
  end

  defp load_role_api_key(role, filename) do
    file_path = Path.join(File.cwd!(), filename)

    case File.read(file_path) do
      {:ok, content} ->
        api_key = String.trim(content)

        if String.length(api_key) > 0 do
          Logger.debug("Loaded #{role} API key from file")
          api_key
        else
          raise_role_api_key_missing_error(role, filename)
        end

      {:error, :enoent} ->
        raise_role_api_key_missing_error(role, filename)

      {:error, reason} ->
        raise "Failed to read #{role} API key file #{file_path}: #{inspect(reason)}"
    end
  end

  defp raise_role_api_key_missing_error(role, filename) do
    raise """
    #{role} API key not found!

    Please run: mix run system_test/setup_tenants.exs

    This will automatically create and save the #{role} API key to #{filename}.
    """
  end

  # Test data creation functions

  @doc """
  Create a test tenant with a unique name.
  """
  def create_test_tenant(name_suffix \\ "") do
    unique_id = generate_test_id()
    tenant_name = "#{@test_prefix}#{unique_id}_#{name_suffix}"

    {:ok, tenant} =
      Tenant.create(
        %{
          name: tenant_name,
          disabled: false
        },
        authorize?: false
      )

    ResourceTracker.track_tenant(tenant.id)
    grant_runner_memberships(tenant.id)
    Logger.info("Created test tenant: #{tenant_name} (#{tenant.id})")

    tenant
  end

  # The runner's API key may act only in tenants its user holds a role in
  # (`AlterneraWeb.OperationalApiAccess`), and nobody is a member of a
  # tenant this function just made — so every `/api/system` and `/api/test`
  # call against it would be refused, the seeding ones fatally. The new tenant
  # therefore gets the same admins the seeded System Test tenant has, whichever
  # user the run's key belongs to. The rows go with the tenant in
  # `cleanup_test_tenant/1`.
  defp grant_runner_memberships(tenant_id) do
    UserTenantMembership
    |> Ash.Query.for_read(:by_tenant, %{tenant_id: @system_test_tenant_id})
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        memberships
        |> Enum.filter(&(&1.role == :tenant_admin and not &1.disabled))
        |> Enum.each(&grant_runner_membership(&1.user_id, tenant_id))

      {:error, error} ->
        Logger.error(
          "[SystemTest] Could not read the System Test admins to mirror onto tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )
    end
  end

  defp grant_runner_membership(user_id, tenant_id) do
    case UserTenantMembership.create(
           %{user_id: user_id, tenant_id: tenant_id, role: :tenant_admin},
           authorize?: false
         ) do
      {:ok, _membership} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[SystemTest] Could not give user #{user_id} a membership in test tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )
    end
  end

  @doc """
  Create a test user with admin access to a tenant.
  """
  def create_test_user(tenant, opts \\ []) do
    unique_id = generate_test_id()
    email = Keyword.get(opts, :email, "#{@test_prefix}user_#{unique_id}@test.com")
    role = Keyword.get(opts, :role, :tenant_admin)

    {:ok, user} =
      User
      |> Ash.Changeset.for_create(
        :register_with_password,
        %{
          email: email,
          password: "TestPassword123!",
          password_confirmation: "TestPassword123!",
          name: "Test User #{unique_id}"
        }
      )
      |> Ash.create!(authorize?: false)

    # Add user to tenant
    {:ok, _membership} =
      Accounts.UserTenantMembership.create(
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          role: role
        },
        authorize?: false
      )

    Logger.info("Created test user: #{email} with role #{role} in tenant #{tenant.id}")

    user
  end

  @doc """
  Create a test client for authentication testing.
  """
  def create_test_client(tenant, opts \\ []) do
    auth_methods = Keyword.get(opts, :auth_methods, [:password])
    auth_match = Keyword.get(opts, :auth_match, :any)
    # Display names are unique in a tenant, and a tenant outlives one test.
    display_name =
      Keyword.get_lazy(opts, :display_name, fn ->
        "Test Client #{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
      end)

    test_control_headers = Keyword.get(opts, :test_control_headers, false)

    {:ok, client} =
      Client.create(
        %{
          tenant_id: tenant.id,
          display_name: display_name,
          auth_methods: auth_methods,
          auth_match: auth_match,
          active: true,
          test_control_headers: test_control_headers
        },
        authorize?: false,
        tenant: tenant.id
      )

    ResourceTracker.track_client(client.id)

    # Extract plaintext password from metadata if available
    password = client.__metadata__[:plaintext_password]

    Logger.info(
      "Created test client: #{client.username} " <>
        "(auth: #{auth_match} of #{inspect(auth_methods)})"
    )

    %{
      client: client,
      username: client.username,
      password: password,
      credentials: build_basic_auth_header(client.username, password)
    }
  end

  @doc """
  Add an IP address to a client for IP-based authentication.
  If the IP is already in use, delete it first and recreate.
  """
  # NOTE: 127.0.0.1 is OFF LIMITS - used by the customer tenant
  def add_test_ip_address(client, ip_address \\ "127.0.0.3") do
    # First, try to delete any existing IP address with this value
    # This handles the case where previous test cleanup failed
    case ProxyIpAddress
         |> Ash.Query.filter(ip_address == ^ip_address)
         |> Ash.read(authorize?: false) do
      {:ok, existing_ips} ->
        for ip <- existing_ips do
          ProxyIpAddress.destroy(ip, authorize?: false, tenant: ip.tenant_id)
        end

      _ ->
        :ok
    end

    {:ok, ip} =
      ProxyIpAddress.create(
        %{
          client_id: client.id,
          tenant_id: client.tenant_id,
          ip_address: ip_address,
          description: "Test IP",
          active: true
        },
        authorize?: false,
        tenant: client.tenant_id
      )

    # Reset the proxy's IP auth cache and reload this address's entry from the
    # row just written, so it is recognized without waiting for a cache refresh.
    case force_clear_ip_cache(ip_address, client.id, client.tenant_id) do
      :ok ->
        Logger.info("Added IP address #{ip_address} to client #{client.id}")
        ip

      {:error, reason} ->
        Logger.error(
          "Failed to seed IP #{ip_address} for client #{client.id} into the " <>
            "proxy's IP cache: #{inspect(reason)}"
        )

        raise "IP cache seeding failed for #{ip_address}: #{inspect(reason)}"
    end
  end

  @doc """
  Force clear the IP authentication cache and insert the new IP directly.
  This is needed after adding/removing IP addresses to ensure immediate recognition.

  Uses HTTP API when available, with local ETS fallback for same-VM tests.
  """
  def force_clear_ip_cache do
    force_clear_ip_cache(nil, nil, nil)
  end

  @doc """
  Force clear the IP authentication cache and reload the specified IP entry from
  the database. Uses the HTTP API to reach the running proxy server.

  Returns `:ok`, or `{:error, reason}` when the address has no active allowlist
  row or resolves to a different client or tenant than the caller expects.
  """
  def force_clear_ip_cache(ip_address, client_id, tenant_id) do
    # Always over the test API. The cache that matters is the running proxy's,
    # and that is never this VM: a test file that calls `Authenticator
    # .init_cache/0` (proxy_authentication_test.exs does) creates a local
    # `:proxy_ip_cache` that nothing reads, and the branch that preferred it
    # sent every seed there instead of to the proxy.
    force_refresh_ip_cache_via_api(
      ip_address: ip_address,
      client_id: client_id,
      tenant_id: tenant_id
    )
  end

  @doc """
  Update tenant's inbound protocol preference.

  ## Options
    - `:http1` - HTTP/1.1 only
    - `:http2` - Allow HTTP/2 and HTTP/1.1

  Returns the updated tenant.
  """
  def update_tenant_inbound_protocol(tenant, preference)
      when preference in [:http1, :http2] do
    protocols =
      case preference do
        :http2 -> [:http1, :https1, :h2c, :h2, :ws, :wss]
        :http1 -> [:http1, :https1]
      end

    case update_tenant_via_api(tenant.id, %{
           allowed_inbound_protocols: protocols,
           inbound_protocol_preference: preference
         }) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated allowed_inbound_protocols to #{inspect(protocols)} (pref=#{preference}) for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update allowed_inbound_protocols: #{inspect(error)}")
        {:error, error}
    end
  end

  # Catch-all for unsupported inbound protocol values
  def update_tenant_inbound_protocol(_tenant, preference) do
    Logger.warning("Unsupported inbound protocol preference: #{inspect(preference)}")
    {:error, {:unsupported_protocol, preference}}
  end

  @doc """
  Update tenant's outbound protocol preference.

  ## Options
    - `:http1` - HTTP/1.1 only
    - `:http2` - Allow HTTP/2 and HTTP/1.1

  Returns the updated tenant.
  """
  def update_tenant_outbound_protocol(tenant, preference)
      when preference in [:http1, :http2] do
    protocols =
      case preference do
        :http1 -> [:http1, :https1]
        :http2 -> [:http1, :https1, :h2c, :h2]
      end

    case update_tenant_via_api(tenant.id, %{
           allowed_outbound_protocols: protocols,
           outbound_protocol_preference: preference,
           http2_fallback_to_http1: true
         }) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated allowed_outbound_protocols to #{inspect(protocols)} (from #{preference}) for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update allowed_outbound_protocols: #{inspect(error)}")
        {:error, error}
    end
  end

  # Catch-all for unsupported outbound protocol values
  def update_tenant_outbound_protocol(_tenant, preference) do
    Logger.warning("Unsupported outbound protocol preference: #{inspect(preference)}")
    {:error, {:unsupported_protocol, preference}}
  end

  @doc """
  Update tenant's SSL skip verification hostnames.

  Add hostnames to the list of hosts that should skip SSL verification.
  Useful for testing with self-signed certificates (e.g., TestServer).

  ## Example

      {:ok, _updated} = update_tenant_ssl_skip_hosts(tenant, ["localhost"])

  Returns the updated tenant.
  """
  def update_tenant_ssl_skip_hosts(tenant, hostnames) when is_list(hostnames) do
    # Use HTTP API to update tenant settings on the running server
    case update_tenant_via_api(tenant.id, %{ssl_skip_verification_hostnames: hostnames}) do
      {:ok, _response} ->
        # Fetch the updated tenant from the database
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated ssl_skip_verification_hostnames to #{inspect(hostnames)} for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update ssl_skip_verification_hostnames: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update save_large_payload_to_file_domains for a tenant via the HTTP API.

  This controls which domains have their large payloads (>64KB) stored to file
  instead of being truncated.

  ## Parameters
    - `tenant` - The tenant struct
    - `domains` - List of domain patterns (e.g., ["localhost", "*.example.com"])

  Returns `{:ok, updated_tenant}` or `{:error, reason}`.
  """
  def update_tenant_file_storage_domains(tenant, domains) when is_list(domains) do
    case update_tenant_via_api(tenant.id, %{save_large_payload_to_file_domains: domains}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated save_large_payload_to_file_domains to #{inspect(domains)} for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update save_large_payload_to_file_domains: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's WebSocket enabled setting.

  Returns the updated tenant.
  """
  def update_tenant_websocket_enabled(tenant, enabled) when is_boolean(enabled) do
    # Map legacy websocket_enabled to new allowed_inbound_protocols field
    protocols =
      if enabled do
        [:http1, :https1, :h2c, :h2, :ws, :wss]
      else
        [:http1, :https1, :h2c, :h2]
      end

    case update_tenant_via_api(tenant.id, %{allowed_inbound_protocols: protocols}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated allowed_inbound_protocols to #{inspect(protocols)} (websocket_enabled=#{enabled}) for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update allowed_inbound_protocols: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's allowed inbound protocols.

  ## Parameters
    - `tenant` - The tenant struct
    - `protocols` - List of protocol atoms (e.g., [:http1, :https1, :h2c, :h2, :ws, :wss])

  Returns the updated tenant.
  """
  def update_tenant_allowed_inbound_protocols(tenant, protocols) when is_list(protocols) do
    case update_tenant_via_api(tenant.id, %{allowed_inbound_protocols: protocols}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated allowed_inbound_protocols to #{inspect(protocols)} for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update allowed_inbound_protocols: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's allowed outbound protocols.

  ## Parameters
    - `tenant` - The tenant struct
    - `protocols` - List of protocol atoms (e.g., [:http1, :https1, :h2c, :h2])

  Returns the updated tenant.
  """
  def update_tenant_allowed_outbound_protocols(tenant, protocols) when is_list(protocols) do
    case update_tenant_via_api(tenant.id, %{allowed_outbound_protocols: protocols}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated allowed_outbound_protocols to #{inspect(protocols)} for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update allowed_outbound_protocols: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's protocol bridging policy.

  ## Parameters
    - `tenant` - The tenant struct
    - `policy` - Bridging policy atom (:any, :same_only, :upgrade_only, :explicit)

  Returns the updated tenant.
  """
  def update_tenant_protocol_bridging(tenant, policy)
      when policy in [:any, :same_only, :upgrade_only, :explicit] do
    case update_tenant_via_api(tenant.id, %{protocol_bridging: policy}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info("Updated protocol_bridging to #{inspect(policy)} for tenant #{tenant.id}")

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update protocol_bridging: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's H1→H2 streaming-bridge control (`:auto`, `:force_on`,
  `:disabled`). `:disabled` makes an H2-only-outbound tenant refuse H1
  inbound (502) instead of bridging.

  Returns the updated tenant.
  """
  def update_tenant_streaming_bridge_h1_to_h2(tenant, value)
      when value in [:auto, :force_on, :disabled] do
    case update_tenant_via_api(tenant.id, %{streaming_bridge_h1_to_h2: value}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)

        Logger.info(
          "Updated streaming_bridge_h1_to_h2 to #{inspect(value)} for tenant #{tenant.id}"
        )

        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update streaming_bridge_h1_to_h2: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's masking settings.

  ## Options
    - `:mask_headers` - List of header names to mask in UI
    - `:mask_query_params` - List of query param names to mask in UI
    - `:mask_body_patterns` - List of regex patterns for body masking
    - `:allow_filter_on_masked_data` - Boolean to allow filtering on masked data

  Returns the updated tenant.
  """
  def update_tenant_masking_settings(tenant, settings) when is_map(settings) do
    case update_tenant_via_api(tenant.id, settings) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)
        Logger.info("Updated masking settings for tenant #{tenant.id}")
        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update masking settings: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's redaction settings.

  ## Options
    - `:redaction_enabled` - Boolean to enable/disable redaction
    - `:redact_headers` - List of header names to permanently redact
    - `:redact_query_params` - List of query param names to permanently redact
    - `:redact_body_patterns` - List of regex patterns for body redaction

  Returns the updated tenant.
  """
  def update_tenant_redaction_settings(tenant, settings) when is_map(settings) do
    case update_tenant_via_api(tenant.id, settings) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)
        Logger.info("Updated redaction settings for tenant #{tenant.id}")
        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update redaction settings: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Get current tenant settings from the database.
  """
  def get_tenant_settings(tenant_id) do
    alias Alternera.Accounts.Tenant

    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} ->
        %{
          redaction_enabled: tenant.redaction_enabled,
          redact_headers: tenant.redact_headers,
          redact_query_params: tenant.redact_query_params,
          redact_body_patterns: tenant.redact_body_patterns,
          mask_headers: tenant.mask_headers,
          mask_query_params: tenant.mask_query_params,
          mask_body_patterns: tenant.mask_body_patterns,
          allow_filter_on_masked_data: tenant.allow_filter_on_masked_data,
          recording_mode: tenant.recording_mode,
          recorded_hosts: tenant.recorded_hosts,
          ignored_hosts: tenant.ignored_hosts,
          # Feature 023 streaming flags
          body_inspect_max_bytes: tenant.body_inspect_max_bytes,
          body_matching_enabled: tenant.body_matching_enabled,
          body_match_max_bytes: tenant.body_match_max_bytes
        }

      {:error, _} ->
        nil
    end
  end

  @doc """
  Update tenant's recording mode settings via the HTTP API.

  ## Recording Modes
    - `:record_all` (default) - Record everything except hosts in `ignored_hosts`
    - `:record_selected` - Only record hosts in `recorded_hosts`

  ## Parameters
    - `tenant` - The tenant struct
    - `settings` - Map with any of:
      - `:recording_mode` - `:record_all` or `:record_selected`
      - `:recorded_hosts` - List of host patterns to record (for record_selected mode)
      - `:ignored_hosts` - List of host patterns to ignore (for record_all mode)

  Returns `{:ok, updated_tenant}` or `{:error, reason}`.
  """
  def update_tenant_recording_settings(tenant, settings) when is_map(settings) do
    case update_tenant_via_api(tenant.id, settings) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)
        Logger.info("Updated recording settings for tenant #{tenant.id}: #{inspect(settings)}")
        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update recording settings: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Update tenant's response timeout setting.

  The minimum allowed value is 1000ms (1 second) and max is 600000ms (10 minutes).
  This setting controls how long the proxy waits for upstream responses.

  ## Parameters
    - `tenant` - The tenant struct
    - `timeout_ms` - Timeout in milliseconds (1000-600000)

  Returns `{:ok, updated_tenant}` or `{:error, reason}`.
  """
  def update_tenant_response_timeout(tenant, timeout_ms)
      when is_integer(timeout_ms) and timeout_ms >= 1000 and timeout_ms <= 600_000 do
    case update_tenant_via_api(tenant.id, %{read_timeout_ms: timeout_ms}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)
        Logger.info("Updated read_timeout_ms to #{timeout_ms} for tenant #{tenant.id}")
        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to update read_timeout_ms: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Reset tenant's response timeout to default (nil = use global default).

  Returns `{:ok, updated_tenant}` or `{:error, reason}`.
  """
  def reset_tenant_response_timeout(tenant) do
    # Set to nil to use global default
    case update_tenant_via_api(tenant.id, %{read_timeout_ms: nil}) do
      {:ok, _response} ->
        alias Alternera.Accounts.Tenant
        {:ok, updated_tenant} = Tenant.get_by_id(%{id: tenant.id}, authorize?: false)
        Logger.info("Reset read_timeout_ms to default for tenant #{tenant.id}")
        {:ok, updated_tenant}

      {:error, error} ->
        Logger.error("Failed to reset read_timeout_ms: #{inspect(error)}")
        {:error, error}
    end
  end

  # An API key carries ONE tenant_id, and `/api/system/*` refuses a key whose
  # tenant does not match the request's (system_controller.ex). The isolation
  # tests configure both system-test tenants, so the key must follow the
  # target tenant. Anything unrecognised keeps today's behaviour — the primary
  # key — rather than guessing.
  #
  # An unconfigured second tenant falls back to the primary key, which the
  # server then refuses with a 403: the isolation tests fail exactly as they
  # did before the second key existed, instead of taking the whole run down
  # from every suite's bootstrap.
  defp api_key_for_tenant(@system_test_2_tenant_id) do
    case fetch_system_test_api_key_2() do
      {:ok, api_key} ->
        api_key

      :error ->
        Logger.warning(
          "No API key configured for system test tenant 2 " <>
            "(#{@system_test_2_tenant_id}); falling back to the tenant 1 key, " <>
            "which /api/system/* will refuse with 403. " <>
            "Run `mix run system_test/setup_tenants.exs`, or set the Observatory " <>
            "target's \"System API Key 2\"."
        )

        get_system_test_api_key()
    end
  end

  defp api_key_for_tenant(_tenant_id), do: get_system_test_api_key()

  @doc """
  Update tenant settings via the HTTP API.
  This calls the running server's API endpoint to update tenant settings,
  which also triggers cache refresh on that server.

  ## Parameters
    - `tenant_id` - The tenant's UUID
    - `params` - Map of settings to update (e.g., `%{allowed_inbound_protocols: ["http1", "https1"]}`)

  Returns `{:ok, response_body}` or `{:error, reason}`.
  """
  def update_tenant_via_api(tenant_id, params) do
    api_key = api_key_for_tenant(tenant_id)

    # Convert values for JSON encoding:
    # - atom values (except nil) → string (e.g. :http2 → "http2")
    # - nil → kept as nil (JSON null), so integer fields can be cleared
    # - lists → kept as-is (Jason encodes atoms in lists as strings)
    # - other values → kept as-is
    json_params =
      params
      |> Enum.map(fn
        {k, nil} -> {to_string(k), nil}
        {k, v} when is_atom(v) -> {to_string(k), to_string(v)}
        {k, v} -> {to_string(k), v}
      end)
      |> Enum.into(%{})

    body = Jason.encode!(json_params)

    do_update_tenant_via_api(tenant_id, body, api_key, _retries = 3)
  end

  defp do_update_tenant_via_api(tenant_id, body, api_key, retries) do
    case Req.patch("http://127.0.0.1:#{@phoenix_port}/api/system/tenants/#{tenant_id}",
           body: body,
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200, body: response_body}} ->
        Logger.debug("Successfully updated tenant #{tenant_id} via API")
        {:ok, response_body}

      # 503: saved, but the proxy has not taken the settings yet.
      {:ok, %{status: status, body: resp_body}} when status in [500, 503] and retries > 0 ->
        Logger.warning(
          "Transient #{status} updating tenant via API (#{retries} retries left): #{inspect(String.slice(to_string(resp_body), 0, 200))}"
        )

        Process.sleep(1000)
        do_update_tenant_via_api(tenant_id, body, api_key, retries - 1)

      {:ok, %{status: status, body: resp_body}} ->
        Logger.error(
          "Failed to update tenant via API (retries_left=#{retries}): status=#{status}, body=#{inspect(resp_body)}"
        )

        {:error, {:api_error, status, resp_body}}

      {:error, _error} when retries > 0 ->
        Logger.warning(
          "HTTP request failed updating tenant via API, retrying (#{retries} left)..."
        )

        Process.sleep(1000)
        do_update_tenant_via_api(tenant_id, body, api_key, retries - 1)

      {:error, error} ->
        Logger.error("HTTP request failed: #{inspect(error)}")
        {:error, {:request_failed, error}}
    end
  end

  @doc """
  Refresh the settings cache on the running proxy server via HTTP API.
  Used for system tests where the test process and proxy server are separate VMs.
  """
  def refresh_remote_settings_cache do
    api_key = get_system_test_api_key()

    case Req.post("http://127.0.0.1:#{@phoenix_port}/api/system/refresh-settings",
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200}} ->
        Logger.debug("Refreshed settings cache on proxy server via HTTP API")
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to refresh settings cache: status=#{status}, body=#{inspect(body)}"
        )

        :ok

      {:error, error} ->
        Logger.warning("HTTP request failed for settings refresh: #{inspect(error)}")
        :ok
    end
  end

  @doc """
  Invalidate the pipelines cache on the running proxy server via HTTP API.
  Used by system tests to ensure newly created pipelines are picked up immediately.

  ## Parameters
    - `tenant_id` - The tenant's UUID (string)

  Returns `:ok` on success or `:ok` on failure (failures are logged but don't cause test failures).
  """
  def invalidate_pipelines_cache(tenant_id) do
    api_key = get_system_test_api_key()
    body = Jason.encode!(%{tenant_id: tenant_id})

    case Req.post("http://127.0.0.1:#{@phoenix_port}/api/system/invalidate-pipelines-cache",
           body: body,
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200}} ->
        Logger.debug("Invalidated pipelines cache for tenant #{tenant_id} via HTTP API")
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to invalidate pipelines cache: status=#{status}, body=#{inspect(body)}"
        )

        :ok

      {:error, error} ->
        Logger.warning("HTTP request failed for pipelines cache invalidation: #{inspect(error)}")

        :ok
    end
  end

  @doc """
  Makes the running proxy use the tenant's pipelines as they are now (the
  System Test tenant's by default).

  Clears the pipeline caches (`invalidate_pipelines_cache/1`), then waits for
  the engine process. The clear is a cast to that process; the engine's stats
  are read by it too, so their answer means the clear has run. A fixed sleep
  did this before, 400 ms after every pipeline a file created.

  It clears the caches itself, so a test that uses it cannot notice that a
  save failed to. Use `wait_for_pipeline_engine/0` where the proxy's own clear
  is enough.
  """
  def settle_pipelines(tenant_id \\ @system_test_tenant_id) do
    :ok = invalidate_pipelines_cache(tenant_id)
    wait_for_pipeline_engine()
  end

  @doc """
  Waits until the running proxy's engine process has handled every message it
  had queued, and clears nothing. A create, update or delete clears the caches
  by itself: after this call the next request shows whether it did.
  """
  def wait_for_pipeline_engine do
    case get_routing_engine_stats() do
      {:ok, _stats} -> :ok
      {:error, reason} -> raise "the pipeline engine did not answer: #{inspect(reason)}"
    end
  end

  @doc """
  Invalidate the tests (mocks/spies) cache on the running proxy server via HTTP API.
  Used by system tests to ensure newly created mocks/spies are picked up immediately.

  ## Parameters
    - `tenant_id` - The tenant's UUID (string)

  Returns `:ok` on success or `:ok` on failure (failures are logged but don't cause test failures).
  """
  def invalidate_tests_cache(tenant_id) do
    api_key = get_system_test_api_key()
    body = Jason.encode!(%{tenant_id: tenant_id})

    case Req.post("http://127.0.0.1:#{@phoenix_port}/api/system/invalidate-tests-cache",
           body: body,
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200}} ->
        Logger.debug("Invalidated tests cache for tenant #{tenant_id} via HTTP API")
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to invalidate tests cache: status=#{status}, body=#{inspect(body)}"
        )

        :ok

      {:error, error} ->
        Logger.warning("HTTP request failed for tests cache invalidation: #{inspect(error)}")
        :ok
    end
  end

  @doc """
  Invalidate all caches (pipelines, tests, settings) on the running proxy server.
  Convenience function that calls all cache invalidation endpoints.

  ## Parameters
    - `tenant_id` - The tenant's UUID (string)

  Returns `:ok` on success or `:ok` on failure (failures are logged but don't cause test failures).
  """
  def invalidate_all_caches(tenant_id) do
    api_key = get_system_test_api_key()
    body = Jason.encode!(%{tenant_id: tenant_id})

    case Req.post("http://127.0.0.1:#{@phoenix_port}/api/system/invalidate-all-caches",
           body: body,
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200}} ->
        Logger.debug("Invalidated all caches for tenant #{tenant_id} via HTTP API")
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning("Failed to invalidate all caches: status=#{status}, body=#{inspect(body)}")

        :ok

      {:error, error} ->
        Logger.warning("HTTP request failed for all caches invalidation: #{inspect(error)}")
        :ok
    end
  end

  # Identity defaults (feature 027): in ip mode requests bind the historical
  # source IP 127.0.0.3 (loopback alias: sudo ifconfig lo0 alias 127.0.0.3 up);
  # in basic mode (TEST_AUTH_MODE=basic) no source bind happens and a default
  # proxy-authorization header is injected instead. Explicit :from_ip/:auth
  # options always win. See TestIdentity.
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # HTTP/2 default initial flow control window size (RFC 7540)
  @http2_initial_window_size 65_535
  # Chunk size for streaming large request bodies
  @request_chunk_size 16_384

  @test_request_id_header "x-test-request-id"

  @doc """
  Make a request through the proxy.

  Returns `{response, test_id}` where:
  - `response` is a map with `:status`, `:headers`, `:body`
  - `test_id` is the unique identifier for this request (use with `wait_for_exchange_by_test_id/2`)

  Options:
  - `:to` - Target URL (required)
  - `:method` - HTTP method (default: :get)
  - `:headers` - Additional headers
  - `:body` - Request body
  - `:auth` - Proxy-Authorization header value (default: TestIdentity.auth_header/1 —
    nil in ip mode, minted Basic credentials in basic mode)
  - `:from_ip` - Source IP to bind to (default: TestIdentity.client_ip/1 —
    127.0.0.3 in ip mode, no bind in basic mode)
  - `:test_id` - Custom test ID (auto-generated if not provided)
  """
  def make_proxy_request(opts) do
    url = Keyword.get(opts, :to, "#{@echo_base_url}/echo")
    method = Keyword.get(opts, :method, :get) |> to_string() |> String.upcase()
    auth = Keyword.get(opts, :auth, TestIdentity.auth_header(:primary))
    headers = Keyword.get(opts, :headers, [])
    test_id = Keyword.get(opts, :test_id, generate_test_request_id())
    body = normalize_request_body(Keyword.get(opts, :body))
    from_ip = Keyword.get(opts, :from_ip, TestIdentity.client_ip(:primary))

    uri = URI.parse(url)
    host = uri.host
    port = uri.port || if(uri.scheme == "https", do: 443, else: 80)
    path = (uri.path || "/") <> if(uri.query, do: "?#{uri.query}", else: "")

    all_headers = build_proxy_request_headers(host, port, test_id, headers, auth, body)
    local_ip = resolve_bind_ip(from_ip)
    scheme = if uri.scheme == "https", do: :https, else: :http
    {connect_opts, upstream_headers} = build_proxy_connect(scheme, all_headers, local_ip)

    case Mint.HTTP.connect(scheme, host, port, connect_opts) do
      {:ok, conn} ->
        response = do_mint_request(conn, method, path, upstream_headers, body)
        {response, test_id}

      {:error, reason} ->
        raise "Failed to connect through proxy: #{inspect(reason)}"
    end
  end

  @doc """
  Runs `make_proxy_request/1` with a wall-clock budget.

  Returns `{:ok, response, test_id}` on success, or `:unreachable` if the
  request raises or does not complete within `timeout_ms`. This lets the
  `:external_network` tests degrade to a graceful skip when the proxy
  environment can't reach the external host: there the upstream TCP connect
  just hangs, and the inner `make_proxy_request/1` recv timeout (180s) far
  exceeds the 60s ExUnit per-test timeout — so without a bound the test trips
  an unrescuable `ExUnit.TimeoutError` instead of taking its documented skip.
  """
  def make_proxy_request_bounded(opts, timeout_ms \\ 20_000) do
    task =
      Task.async(fn ->
        try do
          {response, test_id} = make_proxy_request(opts)
          {:ok, response, test_id}
        rescue
          _ -> :unreachable
        catch
          _, _ -> :unreachable
        end
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, response, test_id}} -> {:ok, response, test_id}
      _ -> :unreachable
    end
  end

  defp normalize_request_body(nil), do: nil
  defp normalize_request_body(""), do: nil
  defp normalize_request_body(b), do: b

  defp build_proxy_request_headers(host, port, test_id, headers, auth, body) do
    all_headers = [
      {"host", "#{host}:#{port}"},
      {@test_request_id_header, test_id}
      | get_test_headers() ++ headers
    ]

    all_headers = maybe_add_proxy_auth(all_headers, auth)
    maybe_add_content_length(all_headers, body)
  end

  defp maybe_add_proxy_auth(headers, nil), do: headers
  defp maybe_add_proxy_auth(headers, auth), do: [{"proxy-authorization", auth} | headers]

  defp maybe_add_content_length(headers, body) when is_binary(body) and byte_size(body) > 0 do
    # Only add Content-Length when the body isn't already framed. Skip if the
    # caller set its own Content-Length (otherwise we'd append a SECOND one —
    # a duplicate-CL request-smuggling vector the proxy now rejects with 400),
    # or if a Transfer-Encoding is present (RFC 7230 §3.3.3 — mutually exclusive).
    already_framed? =
      Enum.any?(headers, fn {k, _v} ->
        String.downcase(k) in ["transfer-encoding", "content-length"]
      end)

    if already_framed?,
      do: headers,
      else: [{"content-length", to_string(byte_size(body))} | headers]
  end

  defp maybe_add_content_length(headers, _body), do: headers

  defp build_proxy_connect(:https, all_headers, local_ip) do
    # For HTTPS CONNECT tunnels, proxy-authorization must be sent during the CONNECT
    # phase (via :proxy_headers), not to the upstream server. Sending it to the upstream
    # violates RFC 9113 §8.2.2 when the upstream negotiates HTTP/2.
    {proxy_auth_headers, upstream_only_headers} =
      Enum.split_with(all_headers, fn {k, _v} ->
        String.downcase(k) == "proxy-authorization"
      end)

    opts = [
      mode: :passive,
      proxy: {:http, @proxy_host, @proxy_port, [transport_opts: local_bind_opts(local_ip)]},
      proxy_headers: proxy_auth_headers,
      transport_opts: [verify: :verify_none]
    ]

    {opts, upstream_only_headers}
  end

  defp build_proxy_connect(:http, all_headers, local_ip) do
    # Since Mint 1.10 the plain-HTTP proxy connection takes only the proxy
    # tuple's own options, so `mode: :passive` must sit there for `recv/3`
    # to work. The HTTPS tunnel path is different: it reads the CONNECT reply
    # from active-mode socket messages and applies the host options after the
    # upgrade, so its proxy tuple must stay without a mode.
    opts = [
      mode: :passive,
      proxy:
        {:http, @proxy_host, @proxy_port,
         [mode: :passive, transport_opts: local_bind_opts(local_ip)]}
    ]

    {opts, all_headers}
  end

  # No source bind in basic identity mode (local_ip is nil there by default).
  defp local_bind_opts(nil), do: []
  defp local_bind_opts(ip), do: [ip: ip]

  defp generate_test_request_id do
    "test_#{:crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false)}"
  end

  defp do_mint_request(conn, method, path, headers, body) do
    # For HTTP/2 with large bodies, use streaming to handle flow control.
    # The initial window is 65,535 bytes; bodies larger than this require
    # chunked sending with wait-and-retry when the window is exhausted.
    is_http2 = conn.__struct__ == Mint.HTTP2
    use_streaming = is_http2 and is_binary(body) and byte_size(body) > @http2_initial_window_size

    if use_streaming do
      do_streaming_mint_request(conn, method, path, headers, body)
    else
      case Mint.HTTP.request(conn, method, path, headers, body) do
        {:ok, conn, ref} ->
          result = receive_mint_response(conn, ref, %{status: nil, headers: [], body: []})
          if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)

          %{
            status: result.status,
            headers: result.headers,
            body: IO.iodata_to_binary(Enum.reverse(result.body))
          }

        {:error, conn, reason} ->
          if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
          raise "Request failed: #{inspect(reason)}"
      end
    end
  end

  defp do_streaming_mint_request(conn, method, path, headers, body) do
    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} ->
        deadline = System.monotonic_time(:millisecond) + 180_000

        # Stream body, accumulating any response frames that arrive early.
        # (Bandit calls the Plug handler immediately on headers received,
        # so the upstream may respond before we finish sending the body.)
        case stream_body_chunks(conn, ref, body, deadline, %{
               status: nil,
               headers: [],
               body: [],
               done: false
             }) do
          {:ok, conn, result} ->
            # Finish collecting any remaining response frames if not already done
            result =
              if result.done do
                result
              else
                receive_mint_response(conn, ref, result)
              end

            if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)

            %{
              status: result.status,
              headers: result.headers,
              body: IO.iodata_to_binary(Enum.reverse(result.body))
            }

          {:error, reason} ->
            if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
            raise "Request failed (body streaming): #{inspect(reason)}"
        end

      {:error, conn, reason} ->
        if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
        raise "Request failed: #{inspect(reason)}"
    end
  end

  defp stream_body_chunks(conn, ref, <<>>, _deadline, result) do
    case Mint.HTTP.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {:ok, conn, result}
      {:error, _conn, reason} -> {:error, reason}
    end
  end

  defp stream_body_chunks(conn, ref, body, deadline, result) do
    remaining_time = deadline - System.monotonic_time(:millisecond)

    if remaining_time <= 0 do
      {:error, :timeout}
    else
      chunk_size = min(@request_chunk_size, byte_size(body))
      <<chunk::binary-size(^chunk_size), rest::binary>> = body

      case send_body_chunk_with_flow_control(conn, ref, chunk, deadline, result) do
        {:ok, conn, result} -> stream_body_chunks(conn, ref, rest, deadline, result)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp send_body_chunk_with_flow_control(conn, ref, chunk, deadline, result) do
    case Mint.HTTP.stream_request_body(conn, ref, chunk) do
      {:ok, conn} ->
        {:ok, conn, result}

      {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, _what, _size}}} ->
        # Window exhausted - wait for WINDOW_UPDATE then retry.
        # Uses Mint.HTTP.recv (passive mode) to process incoming frames.
        # Important: accumulate any response frames received during the wait
        # (server may respond before we finish sending, e.g. Bandit calls Plug
        # handler immediately on request headers, before END_STREAM).
        remaining_time = deadline - System.monotonic_time(:millisecond)

        if remaining_time <= 0 do
          {:error, :timeout}
        else
          case Mint.HTTP.recv(conn, 0, min(remaining_time, 5_000)) do
            {:ok, conn, responses} ->
              result = accumulate_responses(responses, ref, result)
              send_body_chunk_with_flow_control(conn, ref, chunk, deadline, result)

            {:error, _conn, reason, _responses} ->
              {:error, reason}
          end
        end

      {:error, _conn, reason} ->
        {:error, reason}
    end
  end

  # Accumulate response frames received while streaming the request body
  defp accumulate_responses([], _ref, result), do: result

  defp accumulate_responses([{:status, ref, status} | rest], ref, result),
    do: accumulate_responses(rest, ref, %{result | status: status})

  defp accumulate_responses([{:headers, ref, hdrs} | rest], ref, result),
    do: accumulate_responses(rest, ref, %{result | headers: result.headers ++ hdrs})

  defp accumulate_responses([{:data, ref, data} | rest], ref, result),
    do: accumulate_responses(rest, ref, %{result | body: [data | result.body]})

  defp accumulate_responses([{:done, ref} | rest], ref, result),
    do: accumulate_responses(rest, ref, %{result | done: true})

  defp accumulate_responses([_other | rest], ref, result),
    do: accumulate_responses(rest, ref, result)

  defp receive_mint_response(conn, ref, result, retries \\ 0)

  defp receive_mint_response(_conn, _ref, _result, retries) when retries > 100 do
    raise "Timeout waiting for response"
  end

  defp receive_mint_response(conn, ref, result, retries) do
    # 3 minute timeout for large payloads with slow HTTP/2 flow control
    case Mint.HTTP.recv(conn, 0, 180_000) do
      {:ok, conn, []} ->
        receive_mint_response(conn, ref, result, retries + 1)

      {:ok, conn, responses} ->
        {result, done?} =
          Enum.reduce(responses, {result, false}, fn
            {:status, ^ref, status}, {r, _} ->
              {%{r | status: status}, false}

            {:headers, ^ref, hdrs}, {r, _} ->
              {%{r | headers: r.headers ++ hdrs}, false}

            {:data, ^ref, data}, {r, _} ->
              {%{r | body: [data | r.body]}, false}

            {:done, ^ref}, {r, _} ->
              {r, true}

            # A per-stream error (e.g. the proxy answering with H2
            # RST_STREAM, surfaced by Mint as {:error, ref, ...}) is
            # terminal for this request. Without this clause it fell into
            # the catch-all and the loop blocked in recv for the full 180s
            # even though the request had already failed.
            {:error, ^ref, reason}, _acc ->
              raise "Stream error receiving response: #{inspect(reason)}"

            _, acc ->
              acc
          end)

        if done? do
          result
        else
          receive_mint_response(conn, ref, result, 0)
        end

      {:error, _conn, reason, _responses} ->
        raise "Error receiving response: #{inspect(reason)}"
    end
  end

  @doc """
  Make a request through the proxy from a specific IP address.

  This is useful for testing IP-based authentication with different
  loopback aliases (e.g., 127.0.0.2, 127.0.0.3).

  ## Examples

      # Request from 127.0.0.2 (requires loopback alias setup)
      response = make_proxy_request_from_ip("127.0.0.2", to: url, auth: auth)
      # Or with tuple
      response = make_proxy_request_from_ip({127, 0, 0, 3}, to: url, auth: auth)
  """
  def make_proxy_request_from_ip(ip, opts) do
    opts
    |> Keyword.put(:from_ip, ip)
    |> make_proxy_request()
  end

  defp parse_ip(ip_string) when is_binary(ip_string) do
    {:ok, ip} = :inet.parse_address(String.to_charlist(ip_string))
    ip
  end

  # nil = no source bind (basic-auth identity mode); tuples pass through;
  # strings are parsed.
  defp resolve_bind_ip(nil), do: nil
  defp resolve_bind_ip(ip) when is_tuple(ip), do: ip
  defp resolve_bind_ip(ip), do: parse_ip(ip)

  @doc """
  Get the latest HTTP exchange for a tenant.
  """
  def get_latest_exchange(tenant_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.Query.load([:pipelines_applied, :test_executed, :user_agent])
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [exchange]} -> exchange
      {:ok, []} -> nil
      {:error, error} -> raise_traffic_read_error(error, "latest exchange for #{tenant_id}")
    end
  end

  @doc """
  Wait for an HTTP exchange to be recorded in the database.

  Polls the database until an exchange matching the filter is found or timeout.

  ## Options
    - `:timeout` - Maximum time to wait in ms (default: 2000)
    - `:interval` - Polling interval in ms (default: 100)

  ## Examples

      # Wait for any exchange for tenant
      exchange = wait_for_exchange(tenant_id)

      # Wait for exchange matching filter
      exchange = wait_for_exchange(tenant_id, fn ex -> ex.method == "POST" end)

      # Wait with custom timeout
      exchange = wait_for_exchange(tenant_id, fn _ -> true end, timeout: 5000)
  """
  def wait_for_exchange(tenant_id, filter_fn \\ fn _ -> true end, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 2000)
    interval = Keyword.get(opts, :interval, 100)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_exchange(tenant_id, filter_fn, interval, deadline)
  end

  defp do_wait_for_exchange(tenant_id, filter_fn, interval, deadline) do
    exchanges =
      case HttpExchange
           |> Ash.Query.filter(tenant_id == ^tenant_id)
           |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
           |> Ash.Query.sort(requested_at: :desc)
           |> Ash.Query.limit(10)
           |> Ash.Query.load([:pipelines_applied, :test_executed, :user_agent])
           |> Ash.read(authorize?: false, tenant: tenant_id) do
        {:ok, exs} -> exs
        {:error, error} -> raise_traffic_read_error(error, "wait_for_exchange #{tenant_id}")
      end

    case Enum.find(exchanges, filter_fn) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_exchange(tenant_id, filter_fn, interval, deadline)
        else
          nil
        end

      exchange ->
        exchange
    end
  end

  @doc """
  Wait for an exchange with a specific test request ID.

  This is the preferred method for finding exchanges in system tests.
  The test ID is automatically added by `make_proxy_request/1` as the
  `X-Test-Request-Id` header.

  ## Options
    - `:timeout` - Maximum time to wait in ms (default: 5000)
    - `:interval` - Polling interval in ms (default: 100)
    - `:since_seconds` - Only consider exchanges newer than this many seconds
      (default: 300). Bounds the server-side scan via the indexed
      `requested_at` column; without this the controller would scan every
      partition for the JSONB `x-test-request-id` filter.

  ## Example

      {response, test_id} = make_proxy_request(to: url)
      exchange = wait_for_exchange_by_test_id(tenant_id, test_id)
      assert exchange.status_code == 200

  Default 5000 ms accommodates the async commit pipeline under sweep
  load: `HttpExchangeRecorder.build_and_record_async/4` fires a
  `Task.start(commit_fn)` that hits `ExchangeBuffer` (which may flush
  on a 100 ms tick) and then writes via `TrafficRepo`. Fast small
  requests (HEAD, empty-body GET) return to the test process before
  the row is visible, so the test races the commit. 2 s was tight
  even in single-file isolation under load; 5 s holds without masking
  genuine "exchange never recorded" failures within a tolerable
  diagnostic window.
  """
  def wait_for_exchange_by_test_id(tenant_id, test_id, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5000)
    interval = Keyword.get(opts, :interval, 100)
    since_seconds = Keyword.get(opts, :since_seconds, 300)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_exchange_by_test_id(tenant_id, test_id, interval, deadline, since_seconds)
  end

  defp do_wait_for_exchange_by_test_id(tenant_id, test_id, interval, deadline, since_seconds) do
    # Phase 4: Query exchanges via API if available, otherwise use database
    exchanges = api_get_exchanges(tenant_id, test_id, since_seconds)

    exchange = List.first(exchanges)

    case exchange do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_exchange_by_test_id(tenant_id, test_id, interval, deadline, since_seconds)
        else
          nil
        end

      exchange ->
        exchange
    end
  end

  @doc """
  Get all exchanges for a tenant.
  """
  def get_tenant_exchanges(tenant_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.load([:pipelines_applied, :test_executed, :user_agent])
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, exchanges} -> exchanges
      {:error, error} -> raise_traffic_read_error(error, "exchanges for #{tenant_id}")
    end
  end

  # A failed traffic read is always a harness bug — most often a query the
  # partitioned tables refuse for carrying no id bound (`RequireTimeRange`).
  # Reporting it as "no rows" makes every caller flunk with "the proxy never
  # recorded it", which is a different defect and costs an investigation to
  # tell apart.
  defp raise_traffic_read_error(error, context) do
    raise "Traffic read failed (#{context}): #{Exception.message(error)}"
  end

  @doc """
  Clean up HTTP exchanges for a tenant without deleting the tenant itself.
  Useful for system tests that reuse a persistent tenant.
  """
  def cleanup_tenant_exchanges(tenant_id) do
    Logger.debug("Cleaning up exchanges for tenant #{tenant_id}")

    result =
      HttpExchange
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.put_context(
        :unbounded_traffic_scan,
        "system-test cleanup: empty a reusable tenant across all partitions"
      )
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        return_errors?: false
      )

    Logger.debug("Cleanup result for tenant #{tenant_id}: #{inspect(result.status)}")
    :ok
  end

  # Every tenant-scoped resource that must be emptied before a tenant row can
  # be deleted, in deletion order. The tenants FK on each of these tables has
  # NO on_delete action, so a single leftover row makes the tenant destroy
  # fail with "would leave records behind". Order matters where the children point
  # at each other: IP addresses before clients, scenario executions before
  # scenarios, reverse sites before the server certificates they restrict.
  # Tables whose FK already cascades (tests' candidates, reverse-site
  # hostnames, memberships, compiled modules, rate-limit rows, clients and
  # their IP addresses) are omitted — Postgres removes those for us.
  # Clients must be: `Client.destroy` refuses one that has carried traffic
  # (the audit-trail rule), which every client a test authenticates with
  # has, while the tenant delete takes them with it by design. So are the ten partitioned traffic tables
  # (http_exchanges and friends): Postgres has no FK to a partitioned table,
  # so they never block the delete, and dropping the tenant's partitions
  # removes their rows wholesale — see purge_partitioned_rows/1 for the one
  # case that does not cover.
  # Memberships and pipelines are here for a second reason: the Tenant
  # `:destroy` action refuses a tenant that still has EITHER
  # (`Alternera.Accounts.TenantDeletion` — see docs/TENANT_DELETION.md), so
  # a DB-level cascade is no longer enough to get rid of them. Pipelines
  # additionally gained a real FK (ON DELETE RESTRICT) in 20260822112354.
  @tenant_child_resources [
    Alternera.Testing.Test,
    Alternera.Testing.ScenarioExecution,
    Alternera.Testing.Scenario,
    Alternera.Testing.AuthProfile,
    Alternera.Testing.Variable,
    Alternera.Testing.Environment,
    Alternera.Pipelines.Pipeline,
    Alternera.SSL.ProxyClientCertificate,
    Alternera.Proxy.ReverseSite,
    Alternera.SSL.ServerCertificate,
    Alternera.SSL.UpstreamClientCertificate,
    Alternera.SSL.UpstreamCaCertificate,
    Alternera.SSL.TenantCertificate,
    Alternera.Accounts.ApiKey,
    Alternera.Search.SavedSearch,
    Alternera.Accounts.UserTenantMembership
  ]

  # Tenant-scoped tables whose resource has no destroy action at all
  # (CleanupStats is read/create only), deleted with SQL. Their tenants FK
  # still blocks the tenant delete, so they cannot simply be skipped.
  @tenant_child_tables ["cleanup_stats"]

  # How long to wait for the tenant's CA to be provisioned before deleting it.
  # `GenerateTenantCa` provisions via `Task.start` in an after_transaction hook, so
  # a tenant deleted moments after creation (a test that failed early, and its
  # on_exit) can race it: the sweep finds no certificate row, the task inserts
  # one, and the tenant delete then fails on the FK. Only young tenants wait —
  # an older one with no CA has nothing in flight.
  @tenant_ca_wait_ms 3_000
  @tenant_ca_poll_ms 100
  @tenant_ca_race_window_seconds 60

  @doc """
  Clean up a specific test tenant and all its associated data.

  Deletes every child row that would block the tenant delete, disables the
  tenant (the `:destroy` action refuses an enabled one), then deletes it and
  drops its database partitions — a plain destroy leaves those tables orphaned
  in the schema. Returns `:ok`, or `{:error, reason}` without raising so a
  caller sweeping many tenants can continue past a bad one.

  The blocker rules live in `Alternera.Accounts.TenantDeletion`; a refusal
  here means this sweep is missing whatever the error names.
  """
  def cleanup_test_tenant(tenant) do
    tenant_id = tenant.id

    Logger.info("Cleaning up test tenant #{tenant_id}")

    await_tenant_ca(tenant)
    deactivate_tenant_cas(tenant_id)

    Enum.each(@tenant_child_resources, &destroy_tenant_rows(&1, tenant_id))
    Enum.each(@tenant_child_tables, &delete_tenant_table_rows(&1, tenant_id))

    case disable_tenant_for_delete(tenant) do
      :ok ->
        # Only after the row is gone: dropping the partitions of a tenant that
        # still exists would leave it unable to record anything.
        drop_tenant_partitions(tenant_id)
        purge_partitioned_rows(tenant_id)
        Logger.info("Cleaned up test tenant #{tenant_id}")
        :ok

      {:error, error} ->
        Logger.error("Failed to delete test tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp destroy_tenant_rows(resource, tenant_id) do
    result =
      resource
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        # Most of these destroy actions carry non-atomic changes (hooks,
        # validations). Without the stream fallback Ash matches no strategy,
        # returns an error, and deletes NOTHING — which is what the old
        # `return_errors?: false` version was hiding.
        strategy: [:atomic, :atomic_batches, :stream],
        # A primary read without pagination (Pipeline's) cannot be streamed
        # by keyset, so without this the stream strategy is refused too and
        # the tenant's pipelines are never deleted — the tenant delete then refuses
        # on them. A test tenant's rows fit in memory.
        allow_stream_with: :full_read,
        return_errors?: true,
        stop_on_error?: false
      )

    case result.status do
      :success ->
        :ok

      status ->
        # Never silent: a swallowed failure here resurfaces as an opaque FK
        # error on the tenant delete with nothing naming the cause.
        Logger.error(
          "[SystemTest] Cleanup of #{inspect(resource)} for tenant #{tenant_id} " <>
            "finished with status #{inspect(status)} " <>
            "(#{result.error_count} errors): #{inspect(result.errors)}"
        )
    end

    :ok
  rescue
    e ->
      Logger.error(
        "[SystemTest] Cleanup of #{inspect(resource)} for tenant #{tenant_id} crashed: " <>
          Exception.message(e)
      )

      :ok
  end

  # Every new tenant is provisioned an active CA (`GenerateTenantCa`), and an
  # active CA refuses `:destroy` (`RefuseDestroyingActiveCertificate`), which
  # left every ephemeral tenant behind on the tenant_certificates blocker.
  # Deactivating first is what an operator does by hand before deleting a
  # tenant; the refusal stays in place for everyone else. The atomic update
  # sends no notification, and needs none: the `:destroy` that follows
  # delivers `ReleaseTenantCertificate`'s full cleanup, CA files included.
  defp deactivate_tenant_cas(tenant_id) do
    result =
      Alternera.SSL.TenantCertificate
      |> Ash.Query.filter(tenant_id == ^tenant_id and active == true)
      |> Ash.bulk_update(:deactivate, %{},
        authorize?: false,
        tenant: tenant_id,
        strategy: [:atomic],
        return_errors?: true
      )

    case result.status do
      :success ->
        :ok

      status ->
        Logger.error(
          "[SystemTest] Deactivating the CA of tenant #{tenant_id} before delete finished " <>
            "with status #{inspect(status)}: #{inspect(result.errors)}"
        )
    end
  end

  defp delete_tenant_table_rows(table, tenant_id) do
    case Alternera.Repo.query(~s(DELETE FROM "#{table}" WHERE tenant_id = $1), [
           Ecto.UUID.dump!(tenant_id)
         ]) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[SystemTest] Cleanup of #{table} for tenant #{tenant_id} failed: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp await_tenant_ca(tenant) do
    if tenant_young?(tenant) do
      wait_for_tenant_ca(tenant.id, System.monotonic_time(:millisecond) + @tenant_ca_wait_ms)
    else
      :ok
    end
  end

  # Ash's create_timestamp yields a %DateTime{}; the NaiveDateTime clause is
  # there only for a raw-Ecto-loaded struct. Matched explicitly rather than
  # converted under a rescue: the first version called DateTime.from_naive!/2
  # on a %DateTime{}, which raises, and the rescue turned that into "not
  # young" — so the wait below never ran and the race it exists to close
  # stayed open, silently.
  defp tenant_young?(%{inserted_at: %DateTime{} = inserted_at}) do
    DateTime.diff(DateTime.utc_now(), inserted_at) < @tenant_ca_race_window_seconds
  end

  defp tenant_young?(%{inserted_at: %NaiveDateTime{} = inserted_at}) do
    DateTime.diff(DateTime.utc_now(), DateTime.from_naive!(inserted_at, "Etc/UTC")) <
      @tenant_ca_race_window_seconds
  end

  defp tenant_young?(_tenant), do: false

  defp wait_for_tenant_ca(tenant_id, deadline) do
    if tenant_ca_exists?(tenant_id) do
      :ok
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(@tenant_ca_poll_ms)
        wait_for_tenant_ca(tenant_id, deadline)
      else
        Logger.debug("[SystemTest] No CA appeared for young tenant #{tenant_id} — proceeding")
        :ok
      end
    end
  end

  defp tenant_ca_exists?(tenant_id) do
    Alternera.SSL.TenantCertificate
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false, tenant: tenant_id)
    |> Enum.any?()
  rescue
    e ->
      Logger.warning(
        "[SystemTest] Could not check for a CA on tenant #{tenant_id}: #{Exception.message(e)}"
      )

      false
  end

  # Rows a partition drop cannot reach. Each partitioned parent has a GLOBAL
  # default partition, and a tenant whose own partition failed to be created
  # (CreateTenantPartitions logs and moves on) records into that shared table
  # instead — dropping the tenant's partition then leaves those rows behind
  # forever, keyed to a tenant that no longer exists. Runs after the drop, so
  # the tenant's own partition is already gone and this only ever touches the
  # default.
  defp purge_partitioned_rows(tenant_id) do
    for table_type <- PartitionNaming.table_types(),
        PartitionManager.parent_table_exists?(table_type) do
      parent = PartitionNaming.parent_table(table_type)

      case Alternera.Repo.query(~s(DELETE FROM "#{parent}" WHERE tenant_id = $1), [
             Ecto.UUID.dump!(tenant_id)
           ]) do
        {:ok, %{num_rows: 0}} ->
          :ok

        {:ok, %{num_rows: n}} ->
          Logger.info(
            "[SystemTest] Purged #{n} stranded #{parent} rows for tenant #{tenant_id} " <>
              "(its partition was never created)"
          )

        {:error, reason} ->
          Logger.error(
            "[SystemTest] Failed to purge stranded #{parent} rows for tenant " <>
              "#{tenant_id}: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  # The Tenant `:destroy` action refuses an ENABLED tenant, so the sweep has
  # to disable it first. Threads the updated record into the destroy: the
  # blocker check reads the flag from the database, but a stale struct is
  # exactly the trap this suite hit before (c43ff65e).
  defp disable_tenant_for_delete(tenant) do
    case Ash.update(tenant, %{disabled: true}, action: :update, authorize?: false) do
      {:ok, disabled} ->
        # The same primary `:destroy` the admin UI runs (TenantShowLive).
        Ash.destroy(disabled, authorize?: false)

      {:error, error} ->
        Logger.error(
          "[SystemTest] Could not disable tenant #{tenant.id} before delete: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp drop_tenant_partitions(tenant_id) do
    case PartitionManager.drop_tenant_partitions(tenant_id) do
      {:ok, _dropped} ->
        :ok

      {:error, %{failed: failures}} ->
        Logger.error(
          "[SystemTest] Failed to drop partitions for tenant #{tenant_id}: #{inspect(failures)}"
        )

        :ok
    end
  end

  @doc """
  Clean up all tracked test resources.
  """
  def cleanup_all_tracked_resources do
    resources = ResourceTracker.get_all()

    Logger.info("Cleaning up all tracked test resources...")

    # Clean up in reverse order of dependencies
    Enum.each(resources.clients, &cleanup_tracked_client/1)
    Enum.each(resources.tenants, &cleanup_tracked_tenant/1)

    ResourceTracker.clear()

    Logger.info("Cleaned up all tracked resources")
  end

  defp cleanup_tracked_client(client_id) do
    case Client |> Ash.get(client_id, authorize?: false) do
      {:ok, client} ->
        with {:error, error} <- Client.destroy(client, authorize?: false) do
          Logger.error(
            "[SystemTest] Could not delete tracked client #{client_id}: " <>
              inspect(error)
          )
        end

      # Already gone, typically with its tenant. Ash wraps NotFound in an
      # Invalid, but not always — both shapes are benign here (same
      # double-match as `TestController.tenant_ca/2`).
      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} ->
        :ok

      {:error, %Ash.Error.Query.NotFound{}} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[SystemTest] Could not look up tracked client #{client_id}: " <>
            inspect(error)
        )
    end
  rescue
    e ->
      Logger.error(
        "[SystemTest] Cleanup of tracked client #{client_id} crashed: " <>
          Exception.message(e)
      )
  end

  defp cleanup_tracked_tenant(tenant_id) do
    case Tenant |> Ash.get(tenant_id, authorize?: false) do
      {:ok, tenant} ->
        cleanup_test_tenant(tenant)

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} ->
        :ok

      {:error, %Ash.Error.Query.NotFound{}} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[SystemTest] Could not look up tracked tenant #{tenant_id}: #{inspect(error)}"
        )
    end
  rescue
    e ->
      Logger.error(
        "[SystemTest] Cleanup of tracked tenant #{tenant_id} crashed: " <> Exception.message(e)
      )
  end

  @doc """
  Find and clean up any abandoned test data (emergency cleanup).
  """
  def cleanup_abandoned_test_data do
    Logger.info("Looking for abandoned test data...")

    # Find all test tenants (with test_ prefix)
    case Tenant
         |> Ash.Query.filter(like(name, "#{@test_prefix}%"))
         |> Ash.read(authorize?: false) do
      {:ok, test_tenants} ->
        Logger.info("Found #{length(test_tenants)} test tenants to clean up")

        for tenant <- test_tenants do
          cleanup_test_tenant(tenant)
        end

        Logger.info("Abandoned test data cleanup complete")

      _ ->
        Logger.info("No abandoned test tenants found")
    end
  end

  # ============================================================================
  # Test API Helper Functions
  # ============================================================================
  # These functions call the TestController endpoints on the running server.
  # All are behind the test_mode_enabled flag and require API key auth.

  # Base URL for test API calls.
  defp test_api_base_url do
    "http://#{@phoenix_host}:#{@phoenix_port}/api/test"
  end

  # Make an authenticated POST request to a test API endpoint.
  defp test_api_post(path, body \\ %{}) do
    api_key = get_system_test_api_key()
    url = "#{test_api_base_url()}#{path}"

    case Req.post(url,
           json: body,
           headers: [
             {"authorization", "Bearer #{api_key}"}
           ]
         ) do
      {:ok, %{status: 200, body: response_body}} ->
        {:ok, response_body}

      {:ok, %{status: status, body: response_body}} ->
        Logger.warning(
          "[TestAPI] POST #{path} failed: status=#{status}, body=#{inspect(response_body)}"
        )

        {:error, {:api_error, status, response_body}}

      {:error, error} ->
        Logger.warning("[TestAPI] POST #{path} request failed: #{inspect(error)}")
        {:error, {:request_failed, error}}
    end
  end

  # Make an authenticated GET request to a test API endpoint.
  defp test_api_get(path) do
    api_key = get_system_test_api_key()
    url = "#{test_api_base_url()}#{path}"

    case Req.get(url,
           headers: [
             {"authorization", "Bearer #{api_key}"}
           ]
         ) do
      {:ok, %{status: 200, body: response_body}} ->
        {:ok, response_body}

      {:ok, %{status: status, body: response_body}} ->
        Logger.warning(
          "[TestAPI] GET #{path} failed: status=#{status}, body=#{inspect(response_body)}"
        )

        {:error, {:api_error, status, response_body}}

      {:error, error} ->
        Logger.warning("[TestAPI] GET #{path} request failed: #{inspect(error)}")
        {:error, {:request_failed, error}}
    end
  end

  # --- Pipeline steps ---

  @legacy_step_keys [:request_transformations, :response_transformations, :metadata]
  @override_keys ["retry_policy", "timeout_ms", "protocol_preference"]

  @doc """
  Turns pipeline attributes written in the pre-pipelines shape into the
  sections (`with_sections/1`).

  `request_transformations`, `response_transformations` and `metadata`
  (atom or string keys) are replaced by the steps they become, with the
  rule the database migrations use: per side, a Rewrite step holding the
  head transformations as `rewrites` and a Transform step holding the body
  ones as `actions`, without their `type` (each only when it has some), in
  that side's section, the request's followed by a Configuration step
  holding the non-null `retry_policy`, `timeout_ms` and
  `protocol_preference` metadata keys; other metadata keys are dropped.
  Settings carry no `direction` (the section is the phase), and every step
  is marked `"on_error" => "continue"`, as the migration marks the steps
  it moves: a failure is recorded and the exchange goes on, the behaviour
  these attributes always had. Every other key passes through. A map with
  none of the three keys goes through `with_sections/1` alone. The sections
  take the key style of the keys they replace.
  """
  def with_steps(attrs) when is_map(attrs) do
    atom_keys = Enum.filter(@legacy_step_keys, &Map.has_key?(attrs, &1))
    string_keys = Enum.filter(Enum.map(@legacy_step_keys, &to_string/1), &Map.has_key?(attrs, &1))

    if atom_keys == [] and string_keys == [] do
      with_sections(attrs)
    else
      on_receive =
        side_steps(legacy_value(attrs, :request_transformations) || []) ++
          configuration_steps(legacy_value(attrs, :metadata) || %{})

      on_send = side_steps(legacy_value(attrs, :response_transformations) || [])

      key = fn name -> if atom_keys != [], do: name, else: Atom.to_string(name) end

      attrs
      |> Map.drop(@legacy_step_keys ++ Enum.map(@legacy_step_keys, &to_string/1))
      |> Map.put(key.(:on_receive), on_receive)
      |> Map.put(key.(:on_send), on_send)
      |> with_sections()
    end
  end

  @section_keys [:before, :implementation, :after, :on_error]
  @flow_legacy_keys [:on_receive, :on_send, :continue, :on_error]

  @doc """
  Turns pipeline attributes written with `on_receive`, `on_send` and
  `continue` (atom or string keys) into the sections `before`,
  `implementation`, `after` and `on_error`, with the table the stored-data
  migration applied (`Alternera.Pipelines.Flow.from_legacy/2`):
  `continue: true` puts `on_receive` in Before and a Continue step in
  Implementation; `continue: false` or none (the old default) the same with
  an Upstream step. The system tests only run against sites with an
  upstream (the forward proxy, reverse sites with one), so the answer-only
  row never applies. `on_send` becomes After. A map with only `on_error`
  of these keys counts as the old shape too (`continue` defaulted to
  false), so it gets the Upstream step rather than the site's default,
  which is Continue on a reverse site. Every other key passes through; a
  map with a section already, or with none of the old keys, is returned
  unchanged. The sections take the key style of the keys they replace.
  """
  def with_sections(attrs) when is_map(attrs) do
    sectioned? =
      Enum.any?(
        [:before, :implementation, :after],
        &(Map.has_key?(attrs, &1) or Map.has_key?(attrs, Atom.to_string(&1)))
      )

    legacy? =
      Enum.any?(
        @flow_legacy_keys,
        &(Map.has_key?(attrs, &1) or Map.has_key?(attrs, Atom.to_string(&1)))
      )

    if legacy? and not sectioned? do
      sections = Flow.from_legacy(attrs, true)
      atom_keys? = Enum.any?(@flow_legacy_keys, &Map.has_key?(attrs, &1))

      attrs
      |> Map.drop(@flow_legacy_keys ++ Enum.map(@flow_legacy_keys, &Atom.to_string/1))
      |> Map.merge(
        Map.new(@section_keys, fn key ->
          name = Atom.to_string(key)
          {if(atom_keys?, do: key, else: name), Map.fetch!(sections, name)}
        end)
      )
    else
      attrs
    end
  end

  defp side_steps(transformations) do
    {body, head} =
      Enum.split_with(transformations, &(is_map(&1) and (&1["type"] || &1[:type]) == "body"))

    actions = Enum.map(body, &Map.drop(&1, ["type", :type]))

    side_step("rewrite", "rewrites", head) ++ side_step("transform", "actions", actions)
  end

  defp side_step(_plugin, _key, []), do: []

  defp side_step(plugin, key, entries),
    do: [continue_step(plugin, %{key => entries})]

  defp configuration_steps(metadata) do
    overrides =
      for key <- @override_keys,
          value = Map.get(metadata, key, Map.get(metadata, String.to_atom(key))),
          not is_nil(value),
          into: %{},
          do: {key, value}

    if overrides == %{},
      do: [],
      else: [continue_step("configuration", overrides)]
  end

  defp continue_step(plugin, settings),
    do: %{"plugin" => plugin, "settings" => settings, "on_error" => "continue"}

  defp legacy_value(attrs, key), do: Map.get(attrs, key, Map.get(attrs, to_string(key)))

  # --- Pipelines Compilation ---

  @doc """
  Compile and activate pipelines for a tenant via API.

  Returns `{:ok, %{"version" => version, "mode" => mode_str}}` or `{:error, reason}`.
  """
  def compile_and_activate_pipelines(tenant_id, opts \\ []) do
    body = %{"tenant_id" => tenant_id}

    body =
      if opts[:compiler_options] do
        Map.put(body, "compiler_options", opts[:compiler_options])
      else
        body
      end

    test_api_post("/pipelines/compile-and-activate", body)
  end

  @doc """
  Deactivate compiled mode for a tenant, reverting to interpreted mode.

  Returns `:ok` or `{:error, reason}`.
  """
  def deactivate_compiled_mode(tenant_id) do
    case test_api_post("/pipelines/deactivate-compiled", %{"tenant_id" => tenant_id}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Get the current evaluation mode for a tenant via API.

  Returns `"interpreted"` or `"compiled_vN"` string, or `{:error, reason}`.
  """
  def get_evaluation_mode_via_api(tenant_id) do
    case test_api_get("/pipelines/evaluation-mode?tenant_id=#{tenant_id}") do
      {:ok, %{"mode" => mode}} -> {:ok, mode}
      error -> error
    end
  end

  @doc """
  Get compilation status for a tenant via API.

  Returns `{:ok, status_map}` or `{:error, reason}`.
  """
  def get_compilation_status_via_api(tenant_id) do
    case test_api_get("/pipelines/compilation-status?tenant_id=#{tenant_id}") do
      {:ok, %{"status" => status}} -> {:ok, status}
      error -> error
    end
  end

  @doc """
  Get routing engine stats via API.

  Returns `{:ok, stats_map}` or `{:error, reason}`.
  """
  def get_routing_engine_stats do
    case test_api_get("/pipelines/engine-stats") do
      {:ok, %{"stats" => stats}} -> {:ok, stats}
      error -> error
    end
  end

  # --- Auth & Rate Limiting ---

  @doc """
  Clear auth rate limit for a specific IP via API.

  Returns `:ok` or `{:error, reason}`.
  """
  def clear_auth_rate_limit(ip_string) do
    case test_api_post("/auth/clear-rate-limit", %{"ip" => ip_string}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Invalidate client cache via API.

  Returns `:ok` or `{:error, reason}`.
  """
  def invalidate_client_cache_via_api(client_id \\ nil) do
    body = if client_id, do: %{"as_client_id" => client_id}, else: %{}

    case test_api_post("/auth/invalidate-client-cache", body) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Force refresh IP cache via API.

  Without options this clears the proxy's whole IP cache, so the next lookup
  reloads it from the database. With `:ip_address` the proxy reloads that
  address's entry immediately from its allowlist row; `:client_id` and
  `:tenant_id` are checked against that row and a mismatch is an error.

  ## Options
    - `:ip_address` - IP address to reload (optional)
    - `:client_id` - the client the address must resolve to (optional)
    - `:tenant_id` - the tenant the address must belong to (optional)

  Returns `:ok` or `{:error, reason}`.
  """
  def force_refresh_ip_cache_via_api(opts \\ []) do
    body = %{}
    body = if opts[:ip_address], do: Map.put(body, "ip_address", opts[:ip_address]), else: body

    body =
      if opts[:client_id],
        do: Map.put(body, "client_id", opts[:client_id]),
        else: body

    body = if opts[:tenant_id], do: Map.put(body, "tenant_id", opts[:tenant_id]), else: body

    case test_api_post("/auth/force-refresh-ip-cache", body) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Pause rate limiting for a tenant/traffic type via API.

  Returns `:ok` or `{:error, reason}`.
  """
  def pause_rate_limiting(tenant_id, traffic_type) do
    body = %{"tenant_id" => tenant_id, "traffic_type" => to_string(traffic_type)}

    case test_api_post("/rate-limiting/pause", body) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Resume rate limiting for a tenant/traffic type via API.

  Returns `:ok` or `{:error, reason}`.
  """
  def resume_rate_limiting(tenant_id, traffic_type) do
    body = %{"tenant_id" => tenant_id, "traffic_type" => to_string(traffic_type)}

    case test_api_post("/rate-limiting/resume", body) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Get rate limit stats for a tenant/traffic type via API.

  Returns `{:ok, stats_map}` or `{:error, reason}`.
  """
  def get_rate_limit_stats(tenant_id, traffic_type) do
    path = "/rate-limiting/stats?tenant_id=#{tenant_id}&traffic_type=#{traffic_type}"

    case test_api_get(path) do
      {:ok, %{"stats" => stats}} -> {:ok, stats}
      error -> error
    end
  end

  # --- Other ---

  @doc """
  Flush passthrough stats to database via API.

  Returns `:ok` or `{:error, reason}`.
  """
  def flush_passthrough_stats do
    case test_api_post("/passthrough-stats/flush") do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  List pipeline executions for a tenant via API.

  ## Options
    - `:pipeline_id` - Filter by pipeline (optional)
    - `:limit` - Max results (optional, default 100)

  Returns `{:ok, executions_list}` or `{:error, reason}`.
  """
  def list_pipeline_executions(tenant_id, opts \\ []) do
    params = ["tenant_id=#{tenant_id}"]

    params =
      if opts[:pipeline_id],
        do: params ++ ["pipeline_id=#{opts[:pipeline_id]}"],
        else: params

    params = if opts[:limit], do: params ++ ["limit=#{opts[:limit]}"], else: params

    params =
      if opts[:since_seconds],
        do: params ++ ["since_seconds=#{opts[:since_seconds]}"],
        else: params

    path = "/pipeline-executions?#{Enum.join(params, "&")}"

    case test_api_get(path) do
      {:ok, %{"executions" => executions}} -> {:ok, executions}
      error -> error
    end
  end

  # Utility functions

  defp generate_test_id do
    :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
  end

  defp build_basic_auth_header(username, password) do
    credentials = Base.encode64("#{username}:#{password}")
    "Basic #{credentials}"
  end

  @doc """
  Verify that required services are running.
  """
  def verify_services_running do
    proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
    phoenix_port = String.to_integer(System.get_env("PHOENIX_PORT", "4000"))

    proxy_running =
      case :gen_tcp.connect(
             String.to_charlist(@proxy_host),
             proxy_port,
             [:binary, active: false],
             1000
           ) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        _ ->
          false
      end

    phoenix_running =
      case :gen_tcp.connect(~c"127.0.0.1", phoenix_port, [:binary, active: false], 1000) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        _ ->
          false
      end

    if not proxy_running do
      Logger.error("Proxy server not running on port #{proxy_port}!")
      Logger.error("Please start it with: mix phx.server")
    end

    if not phoenix_running do
      Logger.error("Phoenix server not running on port #{phoenix_port}!")
      Logger.error("Please start it with: mix phx.server")
    end

    {proxy_running, phoenix_running}
  end

  @doc """
  Reset the system test tenant to its known baseline defaults before a test file runs.

  This prevents state from one test file bleeding into another when running the full suite.
  Called automatically by Bootstrap.start/0 for the primary system test tenant.

  Resets:
  - allowed_inbound_protocols → all 6, allowed_outbound_protocols → all 4
  - protocol_bridging → :any, allowed_protocol_bridges → []
  - ssl_skip_verification_hostnames → []
  - recording_mode → :record_all, recorded_hosts → [], ignored_hosts → []
  - save_large_payload_to_file_domains → []
  - rate_limit_enabled → false, all rate limit thresholds → nil
  - read_timeout_ms → nil
  - redaction_enabled → false, redact_* lists → []
  - pipeline_error_detail → :none, and the body and bridge settings the
    pipeline files change → what the suite expects

  A setting that any file changes belongs here, even when the file puts the
  old value back on exit: a run killed inside the file never gets there, and
  every later run then reads the left-over value as the one to put back. A
  server restart on 2026-12-30 left `pipeline_error_detail: :pipeline` that
  way, and two files failed in every run after it.

  Resets protocol fields to full access:
  - allowed_inbound_protocols → all 6 protocols
  - allowed_outbound_protocols → all 4 protocols
  - protocol_bridging → :any
  - allowed_protocol_bridges → []
  """
  def reset_tenant_to_defaults(tenant_id) do
    params = %{
      allowed_inbound_protocols: [:http1, :https1, :h2c, :h2, :ws, :wss],
      allowed_outbound_protocols: [:http1, :https1, :h2c, :h2],
      protocol_bridging: :any,
      allowed_protocol_bridges: [],
      inbound_protocol_preference: :http1,
      outbound_protocol_preference: :http1,
      websocket_enabled: true,
      ssl_skip_verification_hostnames: [],
      recording_mode: :record_all,
      recorded_hosts: [],
      ignored_hosts: [],
      save_large_payload_to_file_domains: [],
      rate_limit_enabled: false,
      rate_limit_http_per_second: nil,
      rate_limit_http_per_minute: nil,
      rate_limit_http_per_hour: nil,
      rate_limit_http_per_day: nil,
      rate_limit_http_per_week: nil,
      rate_limit_http_per_month: nil,
      rate_limit_websocket_per_second: nil,
      rate_limit_websocket_per_minute: nil,
      rate_limit_websocket_per_hour: nil,
      rate_limit_websocket_per_day: nil,
      rate_limit_websocket_per_week: nil,
      rate_limit_websocket_per_month: nil,
      read_timeout_ms: nil,
      inbound_http2_max_concurrent_streams: nil,
      redaction_enabled: false,
      redact_headers: [],
      redact_query_params: [],
      redact_body_patterns: [],
      pipeline_error_detail: :none,
      # Off, though a new tenant has it on: a file that needs body steps
      # turns them on itself.
      body_transformations_enabled: false,
      body_matching_enabled: false,
      body_match_max_bytes: 65_536,
      body_inspect_max_bytes: 1_048_576,
      streaming_bridge_h1_to_h2: :auto,
      streaming_bridge_h2_to_h1: :auto,
      bridge_refusal_action: :error,
      ssl_verification_mode: :verify_peer,
      enable_response_decompression: true,
      max_concurrent_connections: nil,
      ignored_diff_patterns: %{},
      streaming_h1_pool_size: nil,
      http2_max_connections_per_host: nil
    }

    case update_tenant_via_api(tenant_id, params) do
      {:ok, _} ->
        Logger.info("[SystemTest] Reset tenant #{tenant_id} to defaults")
        :ok

      {:error, error} ->
        Logger.warning("[SystemTest] Failed to reset tenant to defaults: #{inspect(error)}")
        :ok
    end
  end

  @doc """
  Reset rate limit counters and mode for a tenant via the Phoenix API.

  This clears accumulated request counts (ETS + DB) and resets passthrough mode
  back to :recording. Call this before tests that check rate limiting behavior
  to ensure a clean slate.
  """
  def reset_rate_limit_counters(tenant_id) do
    api_key = api_key_for_tenant(tenant_id)

    body = Jason.encode!(%{"tenant_id" => tenant_id, "reset_mode" => true})

    case Req.post("http://127.0.0.1:#{@phoenix_port}/api/system/reset-rate-limits",
           body: body,
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200}} ->
        Logger.info("[SystemTest] Reset rate limit counters and mode for tenant #{tenant_id}")
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "[SystemTest] Failed to reset rate limits: status=#{status}, body=#{inspect(body)}"
        )

        :ok

      {:error, error} ->
        Logger.warning("[SystemTest] HTTP request failed for rate limit reset: #{inspect(error)}")
        :ok
    end
  end
end
