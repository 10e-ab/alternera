defmodule AlterneraProxy.ProxyClient do
  @moduledoc """
  HTTP client for testing proxy functionality.
  Provides a simple interface for making requests through the proxy server.
  """

  @proxy_url "http://localhost:8888"
  @default_timeout 5000

  @doc """
  Makes a GET request through the proxy.
  """
  def get(url, opts \\ []) do
    request(:get, url, opts)
  end

  @doc """
  Makes a POST request through the proxy.
  """
  def post(url, body, opts \\ []) do
    request(:post, url, Keyword.put(opts, :body, body))
  end

  @doc """
  Makes a PUT request through the proxy.
  """
  def put(url, body, opts \\ []) do
    request(:put, url, Keyword.put(opts, :body, body))
  end

  @doc """
  Makes a PATCH request through the proxy.
  """
  def patch(url, body, opts \\ []) do
    request(:patch, url, Keyword.put(opts, :body, body))
  end

  @doc """
  Makes a DELETE request through the proxy.
  """
  def delete(url, opts \\ []) do
    request(:delete, url, opts)
  end

  @doc """
  Makes a HEAD request through the proxy.
  """
  def head(url, opts \\ []) do
    request(:head, url, opts)
  end

  @doc """
  Makes a generic request through the proxy.

  Options:
    * `:auth` - Authentication credentials as `{username, password}` tuple or map with `:username` and `:password`
    * `:headers` - Additional headers as a list of tuples
    * `:body` - Request body (string or binary)
    * `:timeout` - Request timeout in milliseconds (default: 5000)
    * `:ssl_verify` - Whether to verify SSL certificates (default: false for testing)
  """
  def request(method, url, opts \\ []) do
    auth = Keyword.get(opts, :auth)
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body, "")
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    ssl_verify = Keyword.get(opts, :ssl_verify, false)

    headers = add_auth_header(headers, auth)

    req_opts = [
      method: method,
      url: url,
      headers: headers,
      body: body,
      proxy: @proxy_url,
      receive_timeout: timeout,
      pool_timeout: timeout,
      retry: false
    ]

    # Add SSL options if needed
    req_opts =
      if ssl_verify == false do
        Keyword.put(req_opts, :connect_options, transport_opts: [verify: :verify_none])
      else
        req_opts
      end

    case Req.request(req_opts) do
      {:ok, response} ->
        {:ok, format_response(response)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Makes a CONNECT request to establish a tunnel through the proxy.
  """
  def connect(host, port, opts \\ []) do
    auth = Keyword.get(opts, :auth)
    headers = add_auth_header([], auth)

    # CONNECT requests are special - we need to use lower-level TCP
    # For now, we'll simulate with a regular request
    request(:connect, "#{host}:#{port}", Keyword.put(opts, :headers, headers))
  end

  @doc """
  Tests basic authentication with the proxy.
  """
  def test_auth(username, password, test_url \\ "https://httpbin.org/get") do
    request(:get, test_url, auth: {username, password})
  end

  @doc """
  Tests IP-based authentication (no credentials).
  """
  def test_ip_auth(test_url \\ "https://httpbin.org/get") do
    request(:get, test_url)
  end

  @doc """
  Tests API key authentication.
  """
  def test_api_key_auth(api_key, test_url \\ "https://httpbin.org/get") do
    request(:get, test_url, headers: [{"X-API-Key", api_key}])
  end

  # Private functions

  defp add_auth_header(headers, nil), do: headers

  defp add_auth_header(headers, {username, password}) do
    auth_string = Base.encode64("#{username}:#{password}")
    [{"Proxy-Authorization", "Basic #{auth_string}"} | headers]
  end

  defp add_auth_header(headers, %{username: username, password: password}) do
    add_auth_header(headers, {username, password})
  end

  defp add_auth_header(headers, _), do: headers

  defp format_response(%Req.Response{} = response) do
    %{
      status: response.status,
      headers: response.headers,
      body: response.body
    }
  end
end
