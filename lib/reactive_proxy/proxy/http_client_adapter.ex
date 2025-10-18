defmodule ReactiveProxy.Proxy.HttpClientAdapter do
  @moduledoc """
  HTTP client adapter that uses MintPoolHttpClient for all requests.
  Provides tenant-specific settings integration and error handling.
  """

  require Logger
  alias ReactiveProxy.Settings

  @doc """
  Make an HTTP request using MintPoolHttpClient.

  Returns a normalized response structure that works with the existing proxy server.

  ## Options

    * `:tenant_id` - The tenant ID for connection pooling isolation (defaults to "default")
    * `:timeout` - Request timeout in milliseconds
    * `:follow_redirects` - Whether to follow redirects
    * `:decode_body` - Whether to decode the response body

  """
  def request(method, url, headers, body, opts \\ []) do
    # Get tenant's protocol preference and retry policy from settings cache
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    settings = Settings.get_settings(tenant_id)

    # Add protocol preference to options if not already specified
    opts_with_protocol =
      if Keyword.has_key?(opts, :protocol_preference) do
        opts
      else
        protocol_pref = Map.get(settings, :protocol_preference, :auto)

        Logger.debug(
          "HttpClientAdapter: Tenant #{tenant_id} has protocol_preference: #{inspect(protocol_pref)}"
        )

        Keyword.put(opts, :protocol_preference, protocol_pref)
      end

    # Add retry policy to options if not already specified
    opts_with_retry =
      if Keyword.has_key?(opts_with_protocol, :retry_policy) do
        opts_with_protocol
      else
        retry_policy = Map.get(settings, :retry_policy, :safe)

        Logger.debug(
          "HttpClientAdapter: Tenant #{tenant_id} has retry_policy: #{inspect(retry_policy)}"
        )

        Keyword.put(opts_with_protocol, :retry_policy, retry_policy)
      end

    case ReactiveProxy.Proxy.MintPoolHttpClient.request(
           method,
           url,
           headers,
           body,
           opts_with_retry
         ) do
      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, convert_error_to_req_format(reason)}
    end
  end

  # Convert generic errors to Req-compatible format
  defp convert_error_to_req_format(:timeout), do: %Req.TransportError{reason: :timeout}
  defp convert_error_to_req_format(:pool_timeout), do: %Req.TransportError{reason: :timeout}
  defp convert_error_to_req_format({:error, reason}), do: %Req.TransportError{reason: reason}

  defp convert_error_to_req_format(reason) when is_atom(reason),
    do: %Req.TransportError{reason: reason}

  # Keep error structure intact instead of stringifying it
  defp convert_error_to_req_format(reason), do: %Req.TransportError{reason: reason}

  @doc """
  Get pool statistics for monitoring.
  """
  def get_pool_stats(_host, _port) do
    ReactiveProxy.Proxy.MintPoolHttpClient.get_stats()
  end
end
