defmodule AliveProxy.Proxy.Authenticator do
  @moduledoc """
  Handles proxy authentication with caching for performance.
  Supports both HTTP Basic Authentication (RFC 7617) and IP-based authentication.
  """
  
  require Logger
  alias AliveProxy.Accounts.{ProxyCredential, ProxyIpAddress}
  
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
  Returns {:ok, user_id, auth_info} if authenticated, {:error, reason} otherwise.
  auth_info is a map with :method ("ip", "basic", or "both") and :ip (if IP auth was used).
  """
  def authenticate(headers, client_ip \\ nil) do
    # First try IP-based authentication if client IP is provided
    ip_auth_result = if client_ip, do: authenticate_by_ip(client_ip), else: {:error, :no_ip}
    
    # Check if IP auth succeeded and if the user needs Basic auth
    case ip_auth_result do
      {:ok, user_id, ip, auth_mode} ->
        # IP auth succeeded and we have the auth_mode from cache
        case auth_mode do
          :ip ->
            # IP-only mode - skip Basic auth entirely
            {:ok, user_id, %{method: "ip", ip: ip}}
            
          _auth_mode ->
            # User needs Basic auth (either :basic or :both mode)
            basic_auth_result = case get_proxy_authorization(headers) do
              nil -> {:error, :no_auth_header}
              auth_header -> authenticate_with_header(auth_header)
            end
            
            # Convert new format to old format for check_auth_mode_for_user
            ip_auth_result_old = {:ok, user_id, ip}
            check_auth_mode_for_user(user_id, ip_auth_result_old, basic_auth_result)
        end
        
      _ ->
        # IP auth failed - try Basic authentication
        basic_auth_result = case get_proxy_authorization(headers) do
          nil -> {:error, :no_auth_header}
          auth_header -> authenticate_with_header(auth_header)
        end
        
        # Determine which user is trying to authenticate and their auth mode
        case {ip_auth_result, basic_auth_result} do
          # Basic auth succeeded
          {_, {:ok, user_id}} ->
            check_auth_mode_for_user(user_id, ip_auth_result, basic_auth_result)
            
          # Both failed
          _ ->
            Logger.warning("Authentication failed - no valid credentials found (IP auth: #{inspect(ip_auth_result)}, Basic auth: #{inspect(basic_auth_result)})")
            {:error, :authentication_failed}
        end
    end
  end
  
  defp get_user_auth_mode(user_id) do
    require Ash.Query
    
    case ProxyCredential
         |> Ash.Query.filter(user_id == ^user_id and active == true)
         |> Ash.read(authorize?: false) do
      {:ok, [credential]} ->
        credential.auth_mode
      _ ->
        nil
    end
  end
  
  defp get_auth_modes_for_users(user_ids) do
    require Ash.Query
    
    case ProxyCredential
         |> Ash.Query.filter(user_id in ^user_ids and active == true)
         |> Ash.read(authorize?: false) do
      {:ok, credentials} ->
        Map.new(credentials, fn cred -> {cred.user_id, cred.auth_mode} end)
      _ ->
        %{}
    end
  end
  
  defp check_auth_mode_for_user(user_id, ip_auth_result, basic_auth_result) do
    require Ash.Query
    
    # Extract the IP address if IP auth succeeded
    auth_ip = case ip_auth_result do
      {:ok, _, ip} -> ip
      _ -> nil
    end
    
    case ProxyCredential
         |> Ash.Query.filter(user_id == ^user_id and active == true)
         |> Ash.read(authorize?: false) do
      {:ok, [credential]} ->
        case credential.auth_mode do
          :ip ->
            # Only IP auth required
            if match?({:ok, _, _}, ip_auth_result) do
              {:ok, user_id, %{method: "ip", ip: auth_ip}}
            else
              {:error, :ip_auth_required}
            end
            
          :basic ->
            # Only password auth required
            if match?({:ok, _}, basic_auth_result) do
              {:ok, user_id, %{method: "basic", ip: nil}}
            else
              {:error, :password_auth_required}
            end
            
          :both ->
            # Both IP AND password required
            if match?({:ok, _, _}, ip_auth_result) && match?({:ok, _}, basic_auth_result) do
              {:ok, user_id, %{method: "both", ip: auth_ip}}
            else
              cond do
                !match?({:ok, _, _}, ip_auth_result) -> {:error, :ip_auth_required}
                !match?({:ok, _}, basic_auth_result) -> {:error, :password_auth_required}
                true -> {:error, :authentication_failed}
              end
            end
        end
        
      _ ->
        {:error, :no_credentials}
    end
  end
  
  @doc """
  Build a 407 Proxy Authentication Required response.
  """
  def build_auth_required_response do
    """
    HTTP/1.1 407 Proxy Authentication Required\r
    Proxy-Authenticate: Basic realm="AliveProxy"\r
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
         {:ok, user_id} <- verify_credentials(credentials) do
      {:ok, user_id}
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
      {:ok, user_id} ->
        Logger.debug("✓ Auth cache HIT for username: #{username}")
        {:ok, user_id}
        
      :miss ->
        Logger.debug("✗ Auth cache MISS for username: #{username} - querying database")
        # Cache miss, verify against database
        case verify_from_database(username, password) do
          {:ok, user_id} ->
            # Update cache
            update_cache(cache_key, user_id)
            Logger.debug("✓ Cached credentials for username: #{username}")
            {:ok, user_id}
            
          error ->
            error
        end
    end
  end
  
  defp verify_from_database(username, password) do
    require Ash.Query
    
    case ProxyCredential
         |> Ash.Query.filter(username == ^username and active == true)
         |> Ash.read(authorize?: false) do
      {:ok, [credential]} ->
        # Verify password with Bcrypt
        if Bcrypt.verify_pass(password, credential.password_hash) do
          {:ok, credential.user_id}
        else
          Logger.warning("Invalid password for proxy user: #{username}")
          {:error, :invalid_credentials}
        end
        
      {:ok, []} ->
        Logger.warning("Authentication failed - unknown proxy user: #{username}")
        {:error, :invalid_credentials}
        
      {:error, error} ->
        Logger.error("Database error during proxy auth for user #{username}: #{inspect(error)}")
        {:error, :database_error}
    end
  end
  
  defp check_cache(cache_key) do
    case :ets.lookup(@ets_table, cache_key) do
      [{^cache_key, user_id, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          {:ok, user_id}
        else
          # Expired, remove from cache
          :ets.delete(@ets_table, cache_key)
          :miss
        end
      [] ->
        :miss
    end
  end
  
  defp update_cache(cache_key, user_id) do
    expiry = System.monotonic_time(:millisecond) + @cache_ttl_ms
    :ets.insert(@ets_table, {cache_key, user_id, expiry})
    :ok
  end
  
  defp hash_for_cache(password) do
    # Use a fast hash for cache key (not for security, just for cache lookup)
    :crypto.hash(:sha256, password) |> Base.encode16(case: :lower)
  end
  
  @doc """
  Clear the authentication cache. Useful when credentials are revoked.
  """
  def clear_cache do
    :ets.delete_all_objects(@ets_table)
    :ok
  end
  
  @doc """
  Clear cache entries for a specific user.
  """
  def clear_user_cache(user_id) do
    # Clear basic auth cache
    all_entries = :ets.tab2list(@ets_table)
    
    entries_to_delete = 
      all_entries
      |> Enum.filter(fn {_key, cached_user_id, _expiry} -> 
        cached_user_id == user_id 
      end)
      |> Enum.map(fn {key, _user_id, _expiry} -> key end)
    
    Enum.each(entries_to_delete, &:ets.delete(@ets_table, &1))
    
    # Also refresh IP cache to reflect any changes
    refresh_ip_cache()
    
    :ok
  end
  
  # IP-based authentication functions
  
  defp authenticate_by_ip(client_ip) do
    # Ensure table exists
    ensure_ip_cache_table_exists()
    
    # Check IP cache first
    case :ets.lookup(@ip_cache_table, client_ip) do
      [{^client_ip, user_id, auth_mode, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          Logger.debug("✓ IP cache HIT for #{client_ip} -> user #{user_id} (auth_mode: #{auth_mode})")
          {:ok, user_id, client_ip, auth_mode}
        else
          # Expired, refresh cache
          Logger.debug("✗ IP cache EXPIRED for #{client_ip} - refreshing cache")
          refresh_ip_cache()
          authenticate_by_ip(client_ip)
        end
      # Handle old cache format (3 elements) for backward compatibility
      [{^client_ip, _user_id, expiry}] when is_integer(expiry) ->
        # Old format detected, refresh cache to get auth_mode
        Logger.debug("✗ IP cache old format for #{client_ip} - refreshing cache")
        refresh_ip_cache()
        authenticate_by_ip(client_ip)
      [] ->
        Logger.debug("✗ IP cache MISS for #{client_ip} - checking if refresh needed")
        # Not in cache, check if we need to refresh
        maybe_refresh_ip_cache()
        
        # Check again after potential refresh
        case :ets.lookup(@ip_cache_table, client_ip) do
          [{^client_ip, user_id, auth_mode, _}] -> 
            Logger.debug("✓ IP #{client_ip} found after refresh -> user #{user_id} (auth_mode: #{auth_mode})")
            {:ok, user_id, client_ip, auth_mode}
          [] -> 
            Logger.debug("✗ IP #{client_ip} not found in authorized IP list after refresh")
            {:error, :ip_not_authorized}
        end
    end
  end
  
  defp refresh_ip_cache do
    require Ash.Query
    
    # Ensure table exists
    ensure_ip_cache_table_exists()
    
    Logger.info("Refreshing IP cache from database...")
    
    # Load all active IP addresses with their user's auth_mode
    case ProxyIpAddress
         |> Ash.Query.filter(active == true)
         |> Ash.read(authorize?: false) do
      {:ok, ip_addresses} ->
        expiry = System.monotonic_time(:millisecond) + @cache_ttl_ms
        
        # Clear old entries
        :ets.delete_all_objects(@ip_cache_table)
        
        # Get auth modes for all unique user IDs
        user_ids = ip_addresses |> Enum.map(& &1.user_id) |> Enum.uniq()
        auth_modes = get_auth_modes_for_users(user_ids)
        
        # Insert new entries with auth_mode
        Enum.each(ip_addresses, fn ip ->
          auth_mode = Map.get(auth_modes, ip.user_id, :ip)
          :ets.insert(@ip_cache_table, {ip.ip_address, ip.user_id, auth_mode, expiry})
        end)
        
        # Store refresh timestamp
        :ets.insert(@ip_cache_table, {:last_refresh, System.monotonic_time(:millisecond), expiry})
        
        Logger.info("✓ IP cache refreshed with #{length(ip_addresses)} IP addresses (TTL: #{div(@cache_ttl_ms, 1000)}s)")
        
        :ok
        
      {:error, error} ->
        Logger.error("Failed to refresh IP cache: #{inspect(error)}")
        :error
    end
  end
  
  defp ensure_ip_cache_table_exists do
    if :ets.whereis(@ip_cache_table) == :undefined do
      :ets.new(@ip_cache_table, [:set, :public, :named_table, {:read_concurrency, true}])
    end
  end
  
  defp maybe_refresh_ip_cache do
    ensure_ip_cache_table_exists()
    
    case :ets.lookup(@ip_cache_table, :last_refresh) do
      [{:last_refresh, last_refresh, _}] ->
        # Refresh if more than 1 minute since last refresh
        if System.monotonic_time(:millisecond) - last_refresh > 60_000 do
          refresh_ip_cache()
        end
      [] ->
        # No refresh timestamp, do refresh
        refresh_ip_cache()
    end
  end
end