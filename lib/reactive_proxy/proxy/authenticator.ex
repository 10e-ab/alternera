defmodule ReactiveProxy.Proxy.Authenticator do
  @moduledoc """
  Handles proxy authentication with caching for performance.
  Supports both HTTP Basic Authentication (RFC 7617) and IP-based authentication.
  Now uses ProxyUser instead of ProxyCredential for multitenancy support.
  """

  require Logger
  alias ReactiveProxy.Accounts.ProxyUser

  # Cache TTL: 5 minutes
  @cache_ttl_ms 5 * 60 * 1000
  @ets_table :proxy_auth_cache
  @ip_cache_table :proxy_ip_cache

  @doc """
  Initialize the ETS cache tables for authentication.
  Should be called during application startup.
  """
  def init_cache do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    if :ets.whereis(@ip_cache_table) == :undefined do
      :ets.new(@ip_cache_table, [:set, :public, :named_table, {:read_concurrency, true}])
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
  :tenant_id, and :display_name.
  """
  def authenticate(headers, client_ip \\ nil) do
    # First try IP-based authentication if client IP is provided
    ip_auth_result = if client_ip, do: authenticate_by_ip(client_ip), else: {:error, :no_ip}

    # Check if IP auth succeeded and if the proxy user needs Basic auth
    case ip_auth_result do
      {:ok, proxy_user_id, ip, auth_mode, tenant_id, display_name} ->
        # IP auth succeeded and we have the auth_mode from cache
        case auth_mode do
          :ip ->
            # IP mode - skip Basic auth entirely
            {:ok, proxy_user_id,
             %{method: "ip", ip: ip, tenant_id: tenant_id, display_name: display_name}}

          _auth_mode ->
            # User needs Basic auth (either :basic or :both mode)
            basic_auth_result =
              case get_proxy_authorization(headers) do
                nil -> {:error, :no_auth_header}
                auth_header -> authenticate_with_header(auth_header)
              end

            # Check if basic auth matches the same proxy user
            case basic_auth_result do
              {:ok, ^proxy_user_id, basic_tenant_id, basic_display_name} ->
                # Both auth methods match the same proxy user
                {:ok, proxy_user_id,
                 %{
                   method: "both",
                   ip: ip,
                   tenant_id: basic_tenant_id,
                   display_name: basic_display_name
                 }}

              _ ->
                {:error, :authentication_failed}
            end
        end

      _ ->
        # IP auth failed - try Basic authentication
        basic_auth_result =
          case get_proxy_authorization(headers) do
            nil -> {:error, :no_auth_header}
            auth_header -> authenticate_with_header(auth_header)
          end

        case basic_auth_result do
          {:ok, proxy_user_id, tenant_id, display_name} ->
            # Get the proxy user's auth mode to verify if IP was required
            case get_proxy_user_auth_mode(proxy_user_id) do
              :basic ->
                # Only password required, we're good
                {:ok, proxy_user_id,
                 %{method: "basic", ip: nil, tenant_id: tenant_id, display_name: display_name}}

              :both ->
                # Both IP and password required, but IP auth failed
                {:error, :ip_auth_required}

              _ ->
                # Should not happen (IP-only user authenticated with password?)
                {:error, :authentication_failed}
            end

          _ ->
            Logger.warning(
              "Authentication failed - no valid credentials found (IP auth: #{inspect(ip_auth_result)}, Basic auth: #{inspect(basic_auth_result)})"
            )

            {:error, :authentication_failed}
        end
    end
  end

  defp get_proxy_user_auth_mode(proxy_user_id) do
    require Ash.Query

    # We need to get all tenants since we don't know which one yet
    case ProxyUser
         |> Ash.Query.filter(id == ^proxy_user_id and active == true)
         |> Ash.read(authorize?: false) do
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

  defp authenticate_with_header(auth_header) do
    with {:ok, credentials} <- parse_basic_auth(auth_header),
         {:ok, proxy_user_id, tenant_id, display_name} <- verify_credentials(credentials) do
      {:ok, proxy_user_id, tenant_id, display_name}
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
      {:ok, proxy_user_id, tenant_id, display_name} ->
        Logger.debug("✓ Auth cache HIT for username: #{username}")
        {:ok, proxy_user_id, tenant_id, display_name}

      :miss ->
        Logger.debug("✗ Auth cache MISS for username: #{username} - querying database")
        # Cache miss, verify against database
        case verify_from_database(username, password) do
          {:ok, proxy_user_id, tenant_id, display_name} ->
            # Update cache
            update_cache(cache_key, {proxy_user_id, tenant_id, display_name})
            Logger.debug("✓ Cached credentials for username: #{username}")
            {:ok, proxy_user_id, tenant_id, display_name}

          error ->
            error
        end
    end
  end

  defp verify_from_database(username, password) do
    require Ash.Query

    # by_username expects a map with username parameter
    case ProxyUser.by_username(%{username: username}, authorize?: false) do
      {:ok, [proxy_user | _]} when proxy_user.active == true ->
        # Verify password with Bcrypt (unless IP-only mode)
        if proxy_user.auth_mode == :ip or Bcrypt.verify_pass(password, proxy_user.password_hash) do
          {:ok, proxy_user.id, proxy_user.tenant_id, proxy_user.display_name}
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
    # Ensure table exists
    ensure_ip_cache_table_exists()

    # Check IP cache first
    case :ets.lookup(@ip_cache_table, client_ip) do
      [{^client_ip, proxy_user_id, auth_mode, tenant_id, display_name, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          Logger.debug(
            "✓ IP cache HIT for #{client_ip} -> proxy user #{inspect(proxy_user_id)} (auth_mode: #{auth_mode})"
          )

          {:ok, proxy_user_id, client_ip, auth_mode, tenant_id, display_name}
        else
          Logger.debug("✗ IP cache EXPIRED for #{client_ip} - refreshing cache")
          refresh_ip_cache()
          authenticate_by_ip(client_ip)
        end

      [] ->
        Logger.debug("✗ IP cache MISS for #{client_ip} - checking if refresh needed")
        # Not in cache, check if we need to refresh
        maybe_refresh_ip_cache()

        # Check again after potential refresh
        case :ets.lookup(@ip_cache_table, client_ip) do
          [{^client_ip, proxy_user_id, auth_mode, tenant_id, display_name, _}] ->
            Logger.debug(
              "✓ IP found after refresh: #{client_ip} -> proxy user #{inspect(proxy_user_id)}"
            )

            {:ok, proxy_user_id, client_ip, auth_mode, tenant_id, display_name}

          [] ->
            Logger.debug("✗ IP not authorized: #{client_ip}")
            {:error, :ip_not_authorized}
        end
    end
  end

  defp ensure_ip_cache_table_exists do
    if :ets.whereis(@ip_cache_table) == :undefined do
      :ets.new(@ip_cache_table, [:set, :public, :named_table, {:read_concurrency, true}])
    end
  end

  defp maybe_refresh_ip_cache do
    # Use a simple time-based refresh strategy
    # Check if we've refreshed recently
    case :ets.lookup(@ip_cache_table, :last_refresh) do
      [{:last_refresh, last_refresh_time}] ->
        current_time = System.monotonic_time(:millisecond)

        # Only refresh if it's been more than 1 second since last refresh
        if current_time - last_refresh_time > 1000 do
          refresh_ip_cache()
        end

      [] ->
        # Never refreshed, do it now
        refresh_ip_cache()
    end
  end

  defp refresh_ip_cache do
    Logger.debug("Refreshing IP authentication cache...")
    require Ash.Query

    # We need to get all IP addresses across all tenants for authentication
    # Since we don't know which tenant the request is for yet
    # We'll use Ecto directly to bypass tenant requirements
    import Ecto.Query

    query =
      from ip in "proxy_ip_addresses",
        join: pu in "proxy_users",
        on: ip.proxy_user_id == pu.id,
        where: ip.active == true and pu.active == true,
        select: %{
          ip_address: ip.ip_address,
          proxy_user_id: type(ip.proxy_user_id, Ecto.UUID),
          proxy_user_username: pu.username,
          proxy_user_display_name: pu.display_name,
          proxy_user_auth_mode: pu.auth_mode,
          tenant_id: type(ip.tenant_id, Ecto.UUID)
        }

    case ReactiveProxy.Repo.all(query) do
      ip_addresses when is_list(ip_addresses) ->
        current_time = System.monotonic_time(:millisecond)
        expiry = current_time + @cache_ttl_ms

        # Clear old entries (except last_refresh marker)
        :ets.match_delete(@ip_cache_table, {:_, :_, :_, :_, :_, :_})

        # Add new entries
        Enum.each(ip_addresses, fn ip_data ->
          auth_mode =
            case ip_data.proxy_user_auth_mode do
              "ip" -> :ip
              # Legacy support - convert ip_only to ip
              "ip_only" -> :ip
              "basic" -> :basic
              "ip_and_basic" -> :ip_and_basic
              mode when is_binary(mode) -> String.to_atom(mode)
              mode -> mode
            end

          :ets.insert(
            @ip_cache_table,
            {ip_data.ip_address, ip_data.proxy_user_id, auth_mode, ip_data.tenant_id,
             ip_data.proxy_user_display_name, expiry}
          )

          Logger.debug(
            "Cached IP #{ip_data.ip_address} -> proxy user #{inspect(ip_data.proxy_user_id)} (#{ip_data.proxy_user_display_name}, auth_mode: #{auth_mode})"
          )
        end)

        # Update last refresh time
        :ets.insert(@ip_cache_table, {:last_refresh, current_time})

        Logger.info("IP cache refreshed with #{length(ip_addresses)} active IP addresses")

      error ->
        Logger.error("Failed to refresh IP cache: #{inspect(error)}")
    end
  end

  # Cache helpers

  defp check_cache(cache_key) do
    case :ets.lookup(@ets_table, cache_key) do
      [{^cache_key, value, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          case value do
            {proxy_user_id, tenant_id, display_name} ->
              {:ok, proxy_user_id, tenant_id, display_name}

            _ ->
              # Old cache format, treat as miss
              :miss
          end
        else
          # Expired
          :ets.delete(@ets_table, cache_key)
          :miss
        end

      [] ->
        :miss
    end
  end

  defp update_cache(cache_key, value) do
    expiry = System.monotonic_time(:millisecond) + @cache_ttl_ms
    :ets.insert(@ets_table, {cache_key, value, expiry})
  end

  defp hash_for_cache(password) do
    # Use a fast hash for cache key, not for security
    :crypto.hash(:sha256, password) |> Base.encode16()
  end
end
