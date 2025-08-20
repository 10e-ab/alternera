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
    
    # Pre-load IP addresses into cache
    refresh_ip_cache()
    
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
  Returns {:ok, user_id} if authenticated, {:error, reason} otherwise.
  """
  def authenticate(headers, client_ip \\ nil) do
    # First try IP-based authentication if client IP is provided
    ip_auth_result = if client_ip, do: authenticate_by_ip(client_ip), else: {:error, :no_ip}
    
    # Then try Basic authentication
    basic_auth_result = case get_proxy_authorization(headers) do
      nil -> {:error, :no_auth_header}
      auth_header -> authenticate_with_header(auth_header)
    end
    
    # Check which authentication methods should be used based on user settings
    case {ip_auth_result, basic_auth_result} do
      # IP auth succeeded
      {{:ok, user_id}, _} ->
        # Check if this user allows IP auth
        if user_allows_ip_auth?(user_id) do
          {:ok, user_id}
        else
          # User doesn't allow IP auth, check basic auth
          basic_auth_result
        end
        
      # Basic auth succeeded
      {_, {:ok, user_id}} ->
        # Check if this user allows basic auth
        if user_allows_basic_auth?(user_id) do
          {:ok, user_id}
        else
          # User doesn't allow basic auth, IP auth already failed
          {:error, :auth_mode_not_allowed}
        end
        
      # Both failed
      _ ->
        {:error, :authentication_failed}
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
        Logger.debug("Auth cache hit for username: #{username}")
        {:ok, user_id}
        
      :miss ->
        # Cache miss, verify against database
        case verify_from_database(username, password) do
          {:ok, user_id} ->
            # Update cache
            update_cache(cache_key, user_id)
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
        Logger.warning("Unknown proxy user: #{username}")
        {:error, :invalid_credentials}
        
      {:error, error} ->
        Logger.error("Database error during proxy auth: #{inspect(error)}")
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
    # Check IP cache first
    case :ets.lookup(@ip_cache_table, client_ip) do
      [{^client_ip, user_id, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          {:ok, user_id}
        else
          # Expired, refresh cache
          refresh_ip_cache()
          authenticate_by_ip(client_ip)
        end
      [] ->
        # Not in cache, check if we need to refresh
        maybe_refresh_ip_cache()
        
        # Check again after potential refresh
        case :ets.lookup(@ip_cache_table, client_ip) do
          [{^client_ip, user_id, _}] -> {:ok, user_id}
          [] -> {:error, :ip_not_authorized}
        end
    end
  end
  
  defp refresh_ip_cache do
    require Ash.Query
    
    # Load all active IP addresses
    case ProxyIpAddress
         |> Ash.Query.filter(active == true)
         |> Ash.read(authorize?: false) do
      {:ok, ip_addresses} ->
        expiry = System.monotonic_time(:millisecond) + @cache_ttl_ms
        
        # Clear old entries
        :ets.delete_all_objects(@ip_cache_table)
        
        # Insert new entries
        Enum.each(ip_addresses, fn ip ->
          :ets.insert(@ip_cache_table, {ip.ip_address, ip.user_id, expiry})
        end)
        
        # Store refresh timestamp
        :ets.insert(@ip_cache_table, {:last_refresh, System.monotonic_time(:millisecond), expiry})
        
        :ok
        
      {:error, error} ->
        Logger.error("Failed to refresh IP cache: #{inspect(error)}")
        :error
    end
  end
  
  defp maybe_refresh_ip_cache do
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
  
  defp user_allows_ip_auth?(user_id) do
    require Ash.Query
    
    case ProxyCredential
         |> Ash.Query.filter(user_id == ^user_id and active == true)
         |> Ash.read(authorize?: false) do
      {:ok, [credential]} ->
        credential.auth_mode in [:ip, :both]
      _ ->
        false
    end
  end
  
  defp user_allows_basic_auth?(user_id) do
    require Ash.Query
    
    case ProxyCredential
         |> Ash.Query.filter(user_id == ^user_id and active == true)
         |> Ash.read(authorize?: false) do
      {:ok, [credential]} ->
        credential.auth_mode in [:basic, :both]
      _ ->
        false
    end
  end
end