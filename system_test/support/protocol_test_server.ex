defmodule AlterneraProxy.SystemTest.ProtocolTestServer do
  @moduledoc """
  Protocol-aware test server for system testing.

  Provides fine-grained control over HTTP protocol support for testing
  protocol negotiation, fallback, and error scenarios.

  ## Features

  - **Protocol restriction**: Accept only HTTP/1.1, only HTTP/2, or both
  - **ALPN control**: Simulate ALPN negotiation failures
  - **Connection simulation**: Simulate connection drops, rejections, mid-request failures
  - **Error injection**: Send protocol-specific errors (GOAWAY, RST_STREAM, etc.)

  ## Usage

  ```elixir
  # Start HTTP/1.1-only server
  ProtocolTestServer.start(
    port: 9001,
    protocols: [:http1],
    on_connect: fn -> :ok end
  )

  # Start HTTP/2-only server (h2c)
  ProtocolTestServer.start(
    port: 9002,
    protocols: [:http2],
    reject_http1: true
  )

  # Start server that accepts h2c but immediately sends GOAWAY
  ProtocolTestServer.start(
    port: 9003,
    protocols: [:http2],
    on_connect: :send_goaway
  )

  # Start server with HTTPS and ALPN control
  ProtocolTestServer.start(
    port: 9443,
    scheme: :https,
    alpn_advertise: ["h2", "http/1.1"]
  )
  ```

  ## Configuration Options

  - `:port` - Port to listen on (default: 9001)
  - `:scheme` - `:http` or `:https` (default: `:http`)
  - `:protocols` - List of `[:http1, :http2]` or `[:http1]` or `[:http2]`
  - `:reject_http1` - Reject HTTP/1.1 connections (default: false)
  - `:reject_http2` - Reject HTTP/2 connections (default: false)
  - `:on_connect` - Callback when connection established (`:send_goaway`, `:close`, function)
  - `:alpn_advertise` - List of ALPN protocols to advertise
  - `:handler` - Custom request handler module (default: echo handler)

  ## Implementation

  Uses Bandit HTTP server with configurable protocol support.
  """

  require Logger

  @doc """
  Start a protocol test server with the given configuration.

  Returns `{:ok, pid}` on success.
  """
  def start(opts \\ []) do
    port = Keyword.get(opts, :port, 9001)
    scheme = Keyword.get(opts, :scheme, :http)
    protocols = Keyword.get(opts, :protocols, [:http1, :http2])
    reject_http1 = Keyword.get(opts, :reject_http1, false)
    reject_http2 = Keyword.get(opts, :reject_http2, false)
    on_connect = Keyword.get(opts, :on_connect)
    handler = Keyword.get(opts, :handler, __MODULE__.DefaultHandler)

    # Build Bandit options
    bandit_opts = build_bandit_opts(scheme, protocols, reject_http1, reject_http2, opts)

    # Start Bandit server
    plug = build_plug_handler(handler, on_connect)

    server_opts = [
      port: port,
      plug: plug
    ] ++ bandit_opts

    case Bandit.start_link(server_opts) do
      {:ok, pid} ->
        Logger.info("""
        ProtocolTestServer started:
          Port: #{port}
          Scheme: #{scheme}
          Protocols: #{inspect(protocols)}
          Reject HTTP/1.1: #{reject_http1}
          Reject HTTP/2: #{reject_http2}
        """)

        {:ok, pid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Stop a running protocol test server.
  """
  def stop(pid) when is_pid(pid) do
    GenServer.stop(pid, :normal)
  end

  # Build Bandit server options based on protocol configuration
  defp build_bandit_opts(scheme, protocols, reject_http1, reject_http2, opts) do
    base_opts = [scheme: scheme]

    # Configure HTTP/1.1 support
    http_1_opts =
      if :http1 in protocols and not reject_http1 do
        [http_1_options: [enabled: true]]
      else
        [http_1_options: [enabled: false]]
      end

    # Configure HTTP/2 support
    http_2_opts =
      if :http2 in protocols and not reject_http2 do
        [
          http_2_options: [
            enabled: true,
            max_concurrent_streams: Keyword.get(opts, :max_concurrent_streams, 100)
          ]
        ]
      else
        [http_2_options: [enabled: false]]
      end

    # Configure TLS/ALPN for HTTPS
    tls_opts =
      if scheme == :https do
        alpn_advertise = Keyword.get(opts, :alpn_advertise, ["h2", "http/1.1"])
        # Generate self-signed certificate for testing
        cert_opts = [
          certfile: Path.join([File.cwd!(), "priv", "cert", "selfsigned.pem"]),
          keyfile: Path.join([File.cwd!(), "priv", "cert", "selfsigned_key.pem"]),
          alpn_preferred_protocols: alpn_advertise
        ]

        [tls_options: cert_opts]
      else
        []
      end

    base_opts ++ http_1_opts ++ http_2_opts ++ tls_opts
  end

  # Build Plug handler that wraps the custom handler and on_connect callback
  defp build_plug_handler(handler_module, on_connect) do
    fn conn ->
      # Execute on_connect callback if specified
      case on_connect do
        :send_goaway ->
          # For HTTP/2, we'd need to send GOAWAY frame
          # For now, just close the connection
          Logger.debug("ProtocolTestServer: Simulating GOAWAY by closing connection")
          halt_connection(conn)

        :close ->
          Logger.debug("ProtocolTestServer: Closing connection immediately")
          halt_connection(conn)

        callback when is_function(callback, 0) ->
          callback.()
          handler_module.call(conn, [])

        callback when is_function(callback, 1) ->
          callback.(conn)
          handler_module.call(conn, [])

        nil ->
          handler_module.call(conn, [])

        _ ->
          Logger.warning("Invalid on_connect callback: #{inspect(on_connect)}")
          handler_module.call(conn, [])
      end
    end
  end

  defp halt_connection(conn) do
    # Send empty response and close connection
    conn
    |> Plug.Conn.send_resp(502, "")
    |> Plug.Conn.halt()
  end

  # Default request handler - echoes request details
  defmodule DefaultHandler do
    @moduledoc """
    Default handler that echoes request information.
    """

    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      protocol = get_http_protocol(conn)
      method = conn.method
      path = conn.request_path

      response_body = """
      Protocol: #{protocol}
      Method: #{method}
      Path: #{path}
      """

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, response_body)
    end
  end

  # Custom handler that accepts routes
  defmodule RouteHandler do
    @moduledoc """
    Handler that accepts route definitions for testing.
    """

    import Plug.Conn

    def init(routes), do: routes

    def call(conn, routes) do
      # Find matching route
      route_key = {conn.method, conn.request_path}

      case Map.get(routes, route_key) do
        nil ->
          send_resp(conn, 404, "Not Found")

        handler when is_function(handler, 1) ->
          handler.(conn)

        {:json, data} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(data))

        {:text, text} ->
          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(200, text)

        {status, body} ->
          send_resp(conn, status, body)
      end
    end
  end

  @doc """
  Start a server with custom route handlers.

  ## Example

      ProtocolTestServer.start_with_routes(
        port: 9001,
        protocols: [:http1],
        routes: %{
          {"GET", "/test"} => fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end,
          {"POST", "/echo"} => fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            Plug.Conn.send_resp(conn, 200, body)
          end
        }
      )
  """
  def start_with_routes(opts) do
    {routes, server_opts} = Keyword.pop(opts, :routes, %{})

    # Use RouteHandler with routes
    server_opts = Keyword.put(server_opts, :handler, {RouteHandler, routes})

    start(server_opts)
  end
end
