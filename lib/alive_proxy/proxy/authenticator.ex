defmodule AliveProxy.Proxy.Authenticator do
  @moduledoc """
  Handles proxy authentication with caching for performance.
  Uses HTTP Basic Authentication (RFC 7617) with the Proxy-Authorization header.
  """
  
  require Logger
  alias AliveProxy.Accounts.ProxyCredential
  
  # Cache TTL: 5 minutes
  @cache_ttl_ms 5 * 60 * 1000
  @ets_table :proxy_auth_cache
  
  @doc """
  Initialize the ETS cache table for authentication.
  Should be called during application startup.
  """
  def init_cache do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:set, :public, :named_table, {:read_concurrency, true}])
    end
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
  Authenticate a request using the Proxy-Authorization header.
  Returns {:ok, user_id} if authenticated, {:error, reason} otherwise.
  """
  def authenticate(headers) do
    case get_proxy_authorization(headers) do
      nil ->
        {:error, :no_auth_header}
        
      auth_header ->
        authenticate_with_header(auth_header)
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
    # We need to scan the entire cache since we key by username/password
    all_entries = :ets.tab2list(@ets_table)
    
    entries_to_delete = 
      all_entries
      |> Enum.filter(fn {_key, cached_user_id, _expiry} -> 
        cached_user_id == user_id 
      end)
      |> Enum.map(fn {key, _user_id, _expiry} -> key end)
    
    Enum.each(entries_to_delete, &:ets.delete(@ets_table, &1))
    :ok
  end
end