defmodule ReactiveProxy.Proxy.Authenticator do
  @moduledoc """
  Handles proxy authentication with caching for performance.
  Supports both HTTP Basic Authentication (RFC 7617) and IP-based authentication.
  Now uses ProxyUser instead of ProxyCredential for multitenancy support.

  ## Test Isolation

  For async tests, each test can use its own isolated cache tables:

      setup do
        Authenticator.start_test_instance(self())
        :ok
      end

  This creates private ETS tables for the test process.
  """

  require Logger
  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.Proxy.InternalAuth
  alias ReactiveProxy.Settings.Defaults

  defp cache_ttl_ms, do: Defaults.auth_cache_ttl_ms()

  # Default table names
  @default_auth_table :proxy_auth_cache
  @default_ip_table :proxy_ip_cache

  # Process dictionary keys for test isolation
  @pdict_auth_table_key :authenticator_auth_table
  @pdict_ip_table_key :authenticator_ip_table

  @doc """
  Get the current auth cache table name (from process dictionary or default).
  """
  def auth_table_name do
    Process.get(@pdict_auth_table_key, @default_auth_table)
  end

  @doc """
  Get the current IP cache table name (from process dictionary or default).
  """
  def ip_table_name do
    Process.get(@pdict_ip_table_key, @default_ip_table)
  end

  @doc """
  Start isolated cache tables for a test process.
  Sets up process dictionary so all calls from this process use the isolated tables.
  Returns :ok.
  """
  def start_test_instance(test_pid) when is_pid(test_pid) do
    unique_id = :erlang.phash2({test_pid, System.monotonic_time()})
    auth_table = :"proxy_auth_cache_test_#{unique_id}"
    ip_table = :"proxy_ip_cache_test_#{unique_id}"

    # Store in process dictionary
    Process.put(@pdict_auth_table_key, auth_table)
    Process.put(@pdict_ip_table_key, ip_table)

    # Create the tables
    :ets.new(auth_table, [:set, :public, :named_table, {:read_concurrency, true}])
    :ets.new(ip_table, [:set, :public, :named_table, {:read_concurrency, true}])

    :ok
  end

  @doc """
  Initialize the ETS cache tables for authentication.
  Should be called during application startup.
  """
  def init_cache do
    auth_table = auth_table_name()
    ip_table = ip_table_name()

    if :ets.whereis(auth_table) == :undefined do
      :ets.new(auth_table, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    if :ets.whereis(ip_table) == :undefined do
      :ets.new(ip_table, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    # Don't pre-load IP addresses during init - they'll be loaded on first auth attempt
    # This avoids trying to access the Repo before it's started

    :ok
  end

  @doc """
  Check if a request requires authentication (doesn't have valid auth header).
  Returns true if authentication is required (missing or invalid).
  """
  def requires_auth?(headers) do
    case get_proxy_authorization(headers) do
      nil -> true
      _auth -> false
    end
  end

  @doc """
  Authenticate a request using either IP address or Proxy-Authorization header.
  Returns {:ok, proxy_user_id, auth_info} if authenticated, {:error, reason} otherwise.
  auth_info is a map with :method ("ip", "basic", or "both"), :ip (if IP auth was used),
  :tenant_id, :display_name, and :proxy_user_id (same value as the tuple's second
  element — carried in the map so downstream consumers that only thread auth_info
  can attribute without a parallel positional parameter).
  """
  def authenticate(headers, client_ip \\ nil) do
    start_time = System.monotonic_time(:microsecond)

    result =
      do_authenticate(headers, client_ip)

    duration = System.monotonic_time(:microsecond) - start_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :authentication],
      %{duration: duration},
      %{
        success: match?({:ok, _, _}, result),
        method: extract_auth_method(result),
        tenant_id: extract_tenant_id(result)
      }
    )

    result
  end

  defp do_authenticate(headers, client_ip) do
    # An internal single-use token (Replay/Probe executor looping back through
    # the proxy) wins over IP/basic auth: it names the exact tenant whose
    # exchange is being replayed, which loopback IP attribution can't. Only
    # honored on a loopback connection — the token must never let a remote
    # client assume a tenant. A present-but-invalid token falls through to
    # normal auth (which will reject the `Internal` scheme).
    case maybe_internal_token_auth(headers, client_ip) do
      {:ok, _proxy_user_id, _info} = ok ->
        ok

      :not_internal ->
        do_ip_or_basic_authenticate(headers, client_ip)
    end
  end

  defp do_ip_or_basic_authenticate(headers, client_ip) do
    ip_auth_result = if client_ip, do: authenticate_by_ip(client_ip), else: {:error, :no_ip}
    handle_ip_auth_result(ip_auth_result, headers)
  end

  defp extract_auth_method({:ok, _, %{method: method}}), do: method
  defp extract_auth_method(_), do: nil

  defp extract_tenant_id({:ok, _, %{tenant_id: tenant_id}}), do: tenant_id
  defp extract_tenant_id(_), do: nil

  defp handle_ip_auth_result(
         {:ok, proxy_user_id, ip, :ip, tenant_id, display_name, mock_version, spy_version,
          rule_version},
         _headers
       ) do
    {:ok, proxy_user_id,
     %{
       method: "ip",
       ip: ip,
       tenant_id: tenant_id,
       display_name: display_name,
       proxy_user_id: proxy_user_id,
       mock_version: mock_version,
       spy_version: spy_version,
       rule_version: rule_version
     }}
  end

  defp handle_ip_auth_result(
         {:ok, proxy_user_id, ip, _auth_mode, _tenant_id, _display_name, _mock_version,
          _spy_version, _rule_version},
         headers
       ) do
    verify_both_auth(proxy_user_id, ip, headers)
  end

  defp handle_ip_auth_result(ip_auth_result, headers) do
    basic_auth_result = try_basic_auth(headers)
    handle_basic_only_auth(basic_auth_result, ip_auth_result)
  end

  defp verify_both_auth(proxy_user_id, ip, headers) do
    case try_basic_auth(headers) do
      {:ok, ^proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version} ->
        {:ok, proxy_user_id,
         %{
           method: "both",
           ip: ip,
           tenant_id: tenant_id,
           display_name: display_name,
           proxy_user_id: proxy_user_id,
           mock_version: mock_version,
           spy_version: spy_version,
           rule_version: rule_version
         }}

      _ ->
        {:error, :authentication_failed}
    end
  end

  defp try_basic_auth(headers) do
    case get_proxy_authorization(headers) do
      nil -> {:error, :no_auth_header}
      auth_header -> authenticate_with_header(auth_header)
    end
  end

  defp handle_basic_only_auth(
         {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version},
         _ip_auth_result
       ) do
    case get_proxy_user_auth_mode(proxy_user_id) do
      :basic ->
        {:ok, proxy_user_id,
         %{
           method: "basic",
           ip: nil,
           tenant_id: tenant_id,
           display_name: display_name,
           proxy_user_id: proxy_user_id,
           mock_version: mock_version,
           spy_version: spy_version,
           rule_version: rule_version
         }}

      :both ->
        {:error, :ip_auth_required}

      _ ->
        {:error, :authentication_failed}
    end
  end

  defp handle_basic_only_auth(basic_auth_result, ip_auth_result) do
    Logger.warning(
      "Authentication failed - no valid credentials found (IP auth: #{inspect(ip_auth_result)}, Basic auth: #{inspect(basic_auth_result)})"
    )

    {:error, :authentication_failed}
  end

  defp get_proxy_user_auth_mode(proxy_user_id) do
    require Ash.Query

    # We need to get all tenants since we don't know which one yet
    case ProxyUser
         |> Ash.Query.filter(id == ^proxy_user_id and active == true)
         |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, [proxy_user | _]} ->
        proxy_user.auth_mode

      _ ->
        nil
    end
  end

  @doc """
  Build a 407 Proxy Authentication Required response.
  """
  def build_auth_required_response do
    """
    HTTP/1.1 407 Proxy Authentication Required\r
    Proxy-Authenticate: Basic realm="ReactiveProxy"\r
    Content-Type: text/plain\r
    Content-Length: 29\r
    Connection: close\r
    \r
    Proxy authentication required
    """
  end

  # Private functions

  defp get_proxy_authorization(headers) do
    # Headers can be a map with string keys
    Map.get(headers, "proxy-authorization") || Map.get(headers, "Proxy-Authorization")
  end

  # Returns {:ok, proxy_user_id, auth_info} for a valid internal token on a
  # loopback connection, or :not_internal otherwise (no token, not loopback,
  # or the token is unknown/spent/expired — `InternalAuth.consume/1` is
  # single-use, so this also enforces one-request-per-token).
  defp maybe_internal_token_auth(headers, client_ip) do
    with true <- loopback?(client_ip),
         token when is_binary(token) <- internal_token(headers),
         {:ok, %{tenant_id: tenant_id, record_exchange: record_exchange}} <-
           InternalAuth.consume(token) do
      {:ok, nil,
       %{
         method: "internal",
         ip: client_ip,
         tenant_id: tenant_id,
         display_name: "Internal",
         proxy_user_id: nil,
         # Threaded into the recording ctx so the caller can opt the replay
         # out of being persisted as a new exchange.
         record_exchange: record_exchange,
         mock_version: nil,
         spy_version: nil,
         rule_version: nil
       }}
    else
      _ -> :not_internal
    end
  end

  defp internal_token(headers) do
    case get_proxy_authorization(headers) do
      auth when is_binary(auth) ->
        case String.split(auth, " ", parts: 2) do
          [scheme, token] ->
            if String.downcase(scheme) == "internal", do: String.trim(token), else: nil

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  # Strictly anchored, with each octet bounded to 0–255 and no leading zeros, so
  # a hostile/garbage client_ip string ("127.0.0.1.evil.com", "127.0.0.1 ",
  # "127.999.0.1", or octal-looking "127.01.0.1") can never be treated as
  # loopback. `client_ip` is produced by `:inet.ntoa/1` (the real socket peer),
  # so it's always a clean dotted-quad in practice — this is defense in depth.
  @loopback_v4 ~r/\A127(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}\z/

  defp loopback?(ip) when is_binary(ip) do
    ip in ["::1", "::ffff:127.0.0.1"] or Regex.match?(@loopback_v4, ip)
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_), do: false

  defp authenticate_with_header(auth_header) do
    with {:ok, credentials} <- parse_basic_auth(auth_header),
         {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version} <-
           verify_credentials(credentials) do
      {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version}
    else
      error -> error
    end
  end

  defp parse_basic_auth(auth_header) do
    case String.split(auth_header, " ", parts: 2) do
      ["Basic", encoded] ->
        case Base.decode64(encoded) do
          {:ok, decoded} ->
            case String.split(decoded, ":", parts: 2) do
              [username, password] ->
                {:ok, {username, password}}

              _ ->
                {:error, :invalid_credentials}
            end

          _ ->
            {:error, :invalid_base64}
        end

      _ ->
        {:error, :invalid_auth_scheme}
    end
  end

  defp verify_credentials({username, password}) do
    # Check cache first
    cache_key = {username, hash_for_cache(password)}

    case check_cache(cache_key) do
      {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version} ->
        Logger.debug("✓ Auth cache HIT for username: #{username}")
        {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version}

      :miss ->
        Logger.debug("✗ Auth cache MISS for username: #{username} - querying database")
        # Cache miss, verify against database
        case verify_from_database(username, password) do
          {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version} ->
            # Update cache
            update_cache(
              cache_key,
              {proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version}
            )

            Logger.debug("✓ Cached credentials for username: #{username}")

            {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version}

          error ->
            error
        end
    end
  end

  defp verify_from_database(username, password) do
    require Ash.Query

    # by_username expects a map with username parameter
    case ProxyUser.by_username(%{username: username}, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, [proxy_user | _]} when proxy_user.active == true ->
        # Verify password with Bcrypt (unless IP-only mode)
        if proxy_user.auth_mode == :ip or Bcrypt.verify_pass(password, proxy_user.password_hash) do
          {:ok, proxy_user.id, proxy_user.tenant_id, proxy_user.display_name,
           proxy_user.mock_version, proxy_user.spy_version, proxy_user.rule_version}
        else
          Logger.warning("Invalid password for proxy user: #{username}")
          {:error, :invalid_credentials}
        end

      _ ->
        Logger.warning("No active proxy user found with username: #{username}")
        {:error, :invalid_credentials}
    end
  end

  # IP-based authentication functions

  defp authenticate_by_ip(client_ip) do
    # Fast path: direct ETS lookup without any checks
    # Table is created in init_cache/0 during application startup
    ip_table = ip_table_name()

    case :ets.lookup(ip_table, client_ip) do
      [
        {^client_ip, proxy_user_id, auth_mode, tenant_id, display_name, mock_version, spy_version,
         rule_version, expiry}
      ] ->
        if System.monotonic_time(:millisecond) < expiry do
          {:ok, proxy_user_id, client_ip, auth_mode, tenant_id, display_name, mock_version,
           spy_version, rule_version}
        else
          # Cache expired - refresh and retry
          do_refresh_ip_cache_once()
          retry_ip_lookup(client_ip)
        end

      [] ->
        # Not in cache - try refresh once
        do_refresh_ip_cache_once()
        retry_ip_lookup(client_ip)
    end
  end

  # Separate function for retry to avoid recursion and keep hot path clean
  defp retry_ip_lookup(client_ip) do
    ip_table = ip_table_name()

    case :ets.lookup(ip_table, client_ip) do
      [
        {^client_ip, proxy_user_id, auth_mode, tenant_id, display_name, mock_version, spy_version,
         rule_version, _}
      ] ->
        {:ok, proxy_user_id, client_ip, auth_mode, tenant_id, display_name, mock_version,
         spy_version, rule_version}

      [] ->
        {:error, :ip_not_authorized}
    end
  end

  # Atomic refresh with lock to prevent thundering herd
  defp do_refresh_ip_cache_once do
    ip_table = ip_table_name()
    current_time = System.monotonic_time(:millisecond)

    # Check if cache was recently refreshed successfully (not just locked)
    ttl = cache_ttl_ms()

    case :ets.lookup(ip_table, :last_refresh) do
      [{:last_refresh, last_refresh}] when current_time - last_refresh < ttl ->
        # Cache is still valid, no refresh needed
        :ok

      _ ->
        # Cache needs refresh - try to acquire lock
        acquire_refresh_lock_and_refresh(ip_table, current_time)
    end
  end

  defp acquire_refresh_lock_and_refresh(ip_table, current_time) do
    # Try to acquire lock atomically
    if :ets.insert_new(ip_table, {:refresh_lock, current_time}) do
      # We got the lock, do the refresh
      do_refresh_ip_cache()
    else
      # Lock exists - check if it's from a current refresh or a stale previous one
      case :ets.lookup(ip_table, :refresh_lock) do
        [{:refresh_lock, lock_time}] when current_time - lock_time < 5000 ->
          # Lock is recent - someone is actively refreshing, wait for completion
          wait_or_refresh_ip_cache(ip_table, current_time)

        _ ->
          # Lock is stale (>5s old) or gone - try atomic re-acquire.
          # delete + insert_new prevents multiple processes from all forcing a refresh
          # when they see the same stale lock simultaneously.
          :ets.delete(ip_table, :refresh_lock)

          if :ets.insert_new(ip_table, {:refresh_lock, current_time}) do
            do_refresh_ip_cache()
          else
            # Another process won the race — wait for their refresh
            wait_or_refresh_ip_cache(ip_table, current_time)
          end
      end
    end
  end

  @wait_poll_interval_ms 25
  @wait_timeout_ms 500
  @wait_max_iterations div(@wait_timeout_ms, @wait_poll_interval_ms)

  # Wait for an in-progress IP cache refresh to complete, or take over if it stalls.
  # Polls :last_refresh every 25ms for up to 500ms. On timeout, attempts to re-acquire
  # the lock via delete+insert_new. This is not fully atomic — under simultaneous
  # timeouts, more than one process may win and run concurrent refreshes. This is safe
  # (same DB query, idempotent result) but trades extra DB queries for simplicity.
  defp wait_or_refresh_ip_cache(ip_table, wait_start) do
    Enum.reduce_while(1..@wait_max_iterations, :timeout, fn _i, _acc ->
      Process.sleep(@wait_poll_interval_ms)

      if refresh_completed?(ip_table, wait_start) do
        {:halt, :ok}
      else
        now = System.monotonic_time(:millisecond)

        if now - wait_start >= @wait_timeout_ms do
          {:halt, handle_wait_timeout(ip_table, wait_start, now)}
        else
          {:cont, :timeout}
        end
      end
    end)
  end

  defp refresh_completed?(ip_table, since) do
    case :ets.lookup(ip_table, :last_refresh) do
      [{:last_refresh, t}] when t >= since -> true
      _ -> false
    end
  end

  # Timed out waiting — try to re-acquire lock and refresh ourselves.
  # delete+insert_new is not fully atomic, so multiple waiters may win under load.
  # Losers return :ok without waiting — the caller's retry_ip_lookup may still
  # miss if the refresh isn't done yet, which is acceptable (best-effort).
  defp handle_wait_timeout(ip_table, wait_start, now) do
    if refresh_completed?(ip_table, wait_start) do
      :ok
    else
      :ets.delete(ip_table, :refresh_lock)

      if :ets.insert_new(ip_table, {:refresh_lock, now}) do
        do_refresh_ip_cache()
      end

      :ok
    end
  end

  # Called from do_refresh_ip_cache_once with lock protection
  defp active_ip_query do
    import Ecto.Query

    from ip in "proxy_ip_addresses",
      join: pu in "proxy_users",
      on: ip.proxy_user_id == pu.id,
      where: ip.active == true and pu.active == true,
      select: %{
        ip_address: ip.ip_address,
        proxy_user_id: type(ip.proxy_user_id, Ecto.UUID),
        proxy_user_display_name: pu.display_name,
        proxy_user_auth_mode: pu.auth_mode,
        tenant_id: type(ip.tenant_id, Ecto.UUID),
        mock_version: pu.mock_version,
        spy_version: pu.spy_version,
        rule_version: pu.rule_version
      }
  end

  defp insert_ip_entry(ip_table, ip_data, expiry) do
    auth_mode = parse_auth_mode(ip_data.proxy_user_auth_mode)

    :ets.insert(
      ip_table,
      {ip_data.ip_address, ip_data.proxy_user_id, auth_mode, ip_data.tenant_id,
       ip_data.proxy_user_display_name, ip_data.mock_version, ip_data.spy_version,
       ip_data.rule_version, expiry}
    )
  end

  # Post-invalidation targeted reload: re-resolves one proxy user's active
  # IPs against the committed DB state. Disabled/deleted users simply get no
  # rows, so their entries stay gone. Leaves `:last_refresh` untouched — no
  # false cold start, no full-table reload.
  defp reload_ips_for_proxy_user(ip_table, proxy_user_id) do
    import Ecto.Query

    query =
      from [ip, _pu] in active_ip_query(),
        where: ip.proxy_user_id == type(^proxy_user_id, Ecto.UUID)

    expiry = System.monotonic_time(:millisecond) + cache_ttl_ms()

    query
    |> ReactiveProxy.Repo.all()
    |> Enum.each(&insert_ip_entry(ip_table, &1, expiry))

    :ok
  rescue
    e ->
      # Fail closed for this user only: their entries stay deleted (misses
      # return :ip_not_authorized) until the next successful full refresh.
      Logger.error(
        "Failed to reload IP cache for proxy user #{proxy_user_id}: #{Exception.message(e)}"
      )

      :ok
  end

  defp do_refresh_ip_cache do
    ip_table = ip_table_name()

    query = active_ip_query()

    # Only true when :last_refresh has never been written (first successful load).
    # Sampled here (inside the lock) rather than passed from the caller so it
    # accurately reflects whether this is truly the first successful cache load.
    #
    # Note: in edge cases (stale-lock/timeout recovery), multiple processes may
    # each see cold_start?=true and call AuthRateLimiter.clear/1 — this is safe
    # because clear/1 is idempotent (just deletes the counter).
    #
    # If DB is down and refresh fails (exception or error tuple), :last_refresh
    # stays absent so this remains cold_start? on retries — but clear/1 is only
    # called inside the success branch, so rate limits are preserved until the
    # DB recovers and a refresh actually succeeds.
    cold_start? = :ets.lookup(ip_table, :last_refresh) == []

    try do
      case ReactiveProxy.Repo.all(query) do
        ip_addresses when is_list(ip_addresses) ->
          current_time = System.monotonic_time(:millisecond)
          expiry = current_time + cache_ttl_ms()

          # Clear old IP entries (keep lock and last_refresh markers)
          :ets.match_delete(ip_table, {:_, :_, :_, :_, :_, :_, :_, :_, :_})

          # Add new entries
          Enum.each(ip_addresses, &insert_ip_entry(ip_table, &1, expiry))

          # Update last refresh time (signals to waiting processes that refresh is done)
          :ets.insert(ip_table, {:last_refresh, current_time})
          Logger.info("IP cache refreshed with #{length(ip_addresses)} active IP addresses")

          # On cold-start only, clear AuthRateLimiter for all IPs now in cache.
          # This recovers from race-caused blocks where concurrent connections
          # failed auth before the first cache load completed within this boot.
          # Note: the rate limiter ETS table is already empty on process restart,
          # so this only addresses the window between accepting connections and
          # first successful cache load — not a restart-based bypass vector.
          # We don't clear on routine refreshes to preserve legitimate rate limits.
          if cold_start? do
            Enum.each(ip_addresses, fn ip_data ->
              AuthRateLimiter.clear(ip_data.ip_address)
            end)
          end

        error ->
          Logger.error("Failed to refresh IP cache: #{inspect(error)}")
      end
    rescue
      e ->
        Logger.error("IP cache refresh crashed: #{Exception.message(e)}")
    after
      # Always release the lock so insert_new works on the next refresh cycle
      :ets.delete(ip_table, :refresh_lock)
    end
  end

  defp parse_auth_mode("ip"), do: :ip
  defp parse_auth_mode("ip_only"), do: :ip
  defp parse_auth_mode("basic"), do: :basic
  defp parse_auth_mode("both"), do: :both
  defp parse_auth_mode("ip_and_basic"), do: :ip_and_basic
  defp parse_auth_mode(mode) when is_atom(mode), do: mode

  defp parse_auth_mode(mode) when is_binary(mode) do
    Logger.warning("Unknown auth_mode '#{mode}', defaulting to :ip")
    :ip
  end

  defp parse_auth_mode(_), do: :ip

  # Cache helpers

  defp check_cache(cache_key) do
    auth_table = auth_table_name()

    case :ets.lookup(auth_table, cache_key) do
      [{^cache_key, value, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          case value do
            {proxy_user_id, tenant_id, display_name, mock_version, spy_version, rule_version} ->
              {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version,
               rule_version}

            {proxy_user_id, tenant_id, display_name, mock_version, spy_version} ->
              # Old cache format without rule_version
              {:ok, proxy_user_id, tenant_id, display_name, mock_version, spy_version, nil}

            {proxy_user_id, tenant_id, display_name} ->
              # Old cache format - return with nil versions for backwards compat
              {:ok, proxy_user_id, tenant_id, display_name, nil, nil, nil}

            _ ->
              # Unknown cache format, treat as miss
              :miss
          end
        else
          # Expired
          :ets.delete(auth_table, cache_key)
          :miss
        end

      [] ->
        :miss
    end
  end

  defp update_cache(cache_key, value) do
    auth_table = auth_table_name()
    expiry = System.monotonic_time(:millisecond) + cache_ttl_ms()
    :ets.insert(auth_table, {cache_key, value, expiry})
  end

  @doc """
  Invalidates all auth caches for a specific proxy user.
  Forces re-authentication on next request to pick up version changes.
  """
  def invalidate_proxy_user_cache(proxy_user_id) do
    # Clear IP cache entries for this user
    ip_table = ip_table_name()

    if :ets.whereis(ip_table) != :undefined do
      :ets.match_delete(ip_table, {:_, proxy_user_id, :_, :_, :_, :_, :_, :_, :_})

      # Re-resolve THIS user's entries from the just-committed DB state.
      # Deleting alone locks the user's IPs out until the TTL expires — the
      # miss path (`do_refresh_ip_cache_once/0`) refuses to reload while
      # `:last_refresh` is fresh, so every request from those IPs fails
      # `:ip_not_authorized` and the AuthRateLimiter blocks them after 10
      # misses (2026-07-24 system-test lockout cascade). Deleting the
      # `:last_refresh` marker instead is worse: the next refresh becomes a
      # false cold start (full-table reload + `AuthRateLimiter.clear/1` for
      # every cached IP). A targeted reload touches neither.
      reload_ips_for_proxy_user(ip_table, proxy_user_id)
    end

    # Clear basic auth cache entries for this user
    # The auth cache stores {cache_key, {proxy_user_id, ...}, expiry}
    auth_table = auth_table_name()

    if :ets.whereis(auth_table) != :undefined do
      match_spec = [
        {{:_, {proxy_user_id, :_, :_, :_, :_, :_}, :_}, [], [true]},
        {{:_, {proxy_user_id, :_, :_, :_, :_}, :_}, [], [true]},
        {{:_, {proxy_user_id, :_, :_}, :_}, [], [true]}
      ]

      :ets.select_delete(auth_table, match_spec)
    end

    :ok
  end

  defp hash_for_cache(password) do
    # Use a fast hash for cache key, not for security
    :crypto.hash(:sha256, password) |> Base.encode16()
  end
end
