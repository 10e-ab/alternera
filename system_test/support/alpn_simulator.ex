defmodule AlterneraProxy.SystemTest.AlpnSimulator do
  @moduledoc """
  ALPN (Application-Layer Protocol Negotiation) simulator for testing.

  Simulates various ALPN negotiation scenarios to test proxy behavior
  when upstream servers have different ALPN configurations.

  ## Features

  - **Advertise protocols**: Control which protocols are advertised in TLS handshake
  - **Force protocol**: Advertise one protocol but force another (simulate mismatch)
  - **Reject protocols**: Advertise protocols but reject connection
  - **No ALPN**: Server with no ALPN support (HTTP/1.1 only over TLS)

  ## Usage

  ```elixir
  # Start HTTPS server that advertises h2 but forces HTTP/1.1
  {:ok, pid} = AlpnSimulator.start(
    port: 9443,
    advertise: ["h2", "http/1.1"],
    force: "http/1.1"
  )

  # Start HTTPS server with no ALPN support
  {:ok, pid} = AlpnSimulator.start(
    port: 9444,
    advertise: [],  # No ALPN
    protocols: [:http1]  # Only HTTP/1.1
  )

  # Start server that advertises h2 but rejects connections
  {:ok, pid} = AlpnSimulator.start(
    port: 9445,
    advertise: ["h2"],
    on_connect: :reject
  )
  ```

  ## Common Test Scenarios

  ### Scenario 1: ALPN Mismatch
  Server advertises h2 in ALPN but doesn't actually support it.

  ```elixir
  AlpnSimulator.start(
    port: 9443,
    advertise: ["h2", "http/1.1"],
    force: "http/1.1",  # Client negotiates h2, but server forces HTTP/1.1
    protocols: [:http1]  # Only HTTP/1.1 enabled
  )
  ```

  ### Scenario 2: No ALPN Support
  Legacy HTTPS server without ALPN (HTTP/1.1 only).

  ```elixir
  AlpnSimulator.start(
    port: 9443,
    advertise: [],  # No ALPN support
    protocols: [:http1]
  )
  ```

  ### Scenario 3: H2 Only
  Server that only supports HTTP/2 over TLS.

  ```elixir
  AlpnSimulator.start(
    port: 9443,
    advertise: ["h2"],
    protocols: [:http2]
  )
  ```

  ## Implementation

  Uses Bandit HTTP server with custom TLS configuration for ALPN control.
  Note: Full ALPN forcing requires custom TLS callback, which may be
  limited by Erlang/OTP TLS implementation.
  """

  require Logger

  @doc """
  Start an ALPN simulator server.

  ## Options

  - `:port` - Port to listen on (default: 9443)
  - `:advertise` - List of ALPN protocols to advertise (e.g., `["h2", "http/1.1"]`)
  - `:force` - Force specific protocol despite ALPN negotiation
  - `:protocols` - Actual protocols supported by server (`:http1`, `:http2`, or both)
  - `:on_connect` - Callback when connection established (`:reject`, `:close`, function)
  - `:handler` - Custom request handler (default: echo handler)
  - `:cert_file` - Path to TLS certificate (default: self-signed)
  - `:key_file` - Path to TLS private key (default: self-signed)

  Returns `{:ok, pid}` on success.
  """
  def start(opts \\ []) do
    port = Keyword.get(opts, :port, 9443)
    advertise = Keyword.get(opts, :advertise, ["h2", "http/1.1"])
    force_protocol = Keyword.get(opts, :force)
    protocols = Keyword.get(opts, :protocols, [:http1, :http2])
    on_connect = Keyword.get(opts, :on_connect)
    handler = Keyword.get(opts, :handler, __MODULE__.DefaultHandler)

    # Build TLS options with ALPN
    tls_opts = build_tls_opts(advertise, force_protocol, opts)

    # Build HTTP protocol options
    http_opts = build_http_opts(protocols)

    # Build request handler
    plug = build_plug_handler(handler, on_connect)

    # Start Bandit server
    server_opts =
      [
        port: port,
        plug: plug,
        scheme: :https
      ] ++ tls_opts ++ http_opts

    case Bandit.start_link(server_opts) do
      {:ok, pid} ->
        Logger.info("""
        AlpnSimulator started:
          Port: #{port}
          ALPN advertise: #{inspect(advertise)}
          Force protocol: #{inspect(force_protocol)}
          Protocols: #{inspect(protocols)}
        """)

        {:ok, pid}

      {:error, reason} ->
        Logger.error("Failed to start AlpnSimulator: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Stop a running ALPN simulator server.
  """
  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal, 5000)
      catch
        :exit, _ -> :ok
      end
    else
      :ok
    end
  end

  # Build TLS options with ALPN configuration
  defp build_tls_opts(advertise, force_protocol, opts) do
    # Get certificate paths (use self-signed for testing)
    cert_file =
      Keyword.get(opts, :cert_file, Path.join([File.cwd!(), "priv", "cert", "selfsigned.pem"]))

    key_file =
      Keyword.get(
        opts,
        :key_file,
        Path.join([File.cwd!(), "priv", "cert", "selfsigned_key.pem"])
      )

    base_tls_opts = [
      certfile: cert_file,
      keyfile: key_file
    ]

    # NOTE: Bandit 1.10+ builds ALPN automatically from http_1_options and http_2_options
    # We cannot manually specify alpn_preferred_protocols anymore
    # The ALPN will always match which protocols are enabled
    if advertise != [] or force_protocol do
      Logger.warning("""
      AlpnSimulator: :advertise and :force_protocol options are ignored in Bandit 1.10+.
      ALPN is automatically configured based on http_1_options and http_2_options.
      To test different ALPN scenarios, configure which HTTP versions are enabled.
      """)
    end

    # Bandit 1.10+ expects TLS options at the top level, not nested
    # Return just the base TLS options (certfile, keyfile)
    base_tls_opts
  end

  # Build HTTP protocol options
  defp build_http_opts(protocols) do
    http_1_opts =
      if :http1 in protocols do
        [http_1_options: [enabled: true]]
      else
        [http_1_options: [enabled: false]]
      end

    http_2_opts =
      if :http2 in protocols do
        [http_2_options: [enabled: true]]
      else
        [http_2_options: [enabled: false]]
      end

    http_1_opts ++ http_2_opts
  end

  # Build Plug handler
  defp build_plug_handler(handler_module, on_connect) do
    fn conn, _opts ->
      case on_connect do
        :reject ->
          Logger.debug("AlpnSimulator: Rejecting connection")
          halt_connection(conn, 502)

        :close ->
          Logger.debug("AlpnSimulator: Closing connection")
          halt_connection(conn, 502)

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

  defp halt_connection(conn, status) do
    conn
    |> Plug.Conn.send_resp(status, "Connection rejected")
    |> Plug.Conn.halt()
  end

  # Default handler that echoes request info
  defmodule DefaultHandler do
    @moduledoc """
    Default handler that echoes request information including negotiated protocol.
    """

    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      # Drain the request body to prevent HTTP/2 flow control deadlock.
      # Without this, Bandit fills its receive buffer and stops sending
      # WINDOW_UPDATEs, stalling the proxy indefinitely.
      conn = drain_request_body(conn)

      protocol = get_http_protocol(conn)
      method = conn.method
      path = conn.request_path

      # Try to get ALPN negotiated protocol from connection
      alpn_protocol = get_alpn_protocol(conn)

      response_body = """
      HTTP Protocol: #{protocol}
      ALPN Negotiated: #{inspect(alpn_protocol)}
      Method: #{method}
      Path: #{path}
      """

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, response_body)
    end

    defp drain_request_body(conn) do
      case Plug.Conn.read_body(conn, length: 10_000_000) do
        {:ok, _body, conn} -> conn
        {:more, _partial, conn} -> drain_request_body(conn)
        {:error, _reason} -> conn
      end
    end

    defp get_alpn_protocol(conn) do
      # Try to extract ALPN info from adapter/transport
      # This is Bandit-specific
      case conn.adapter do
        {Bandit.Adapter, %{transport: _transport}} ->
          # Try to get negotiated protocol from TLS connection
          # This would require digging into the transport state
          # For now, just return nil
          nil

        _ ->
          nil
      end
    end
  end

  @doc """
  Helper to create certificate files for testing if they don't exist.

  Generates a self-signed certificate for localhost testing.
  """
  def ensure_test_certificate do
    cert_dir = Path.join([File.cwd!(), "priv", "cert"])
    cert_file = Path.join(cert_dir, "selfsigned.pem")
    key_file = Path.join(cert_dir, "selfsigned_key.pem")

    if File.exists?(cert_file) and File.exists?(key_file) do
      {:ok, cert_file, key_file}
    else
      # Create cert directory
      File.mkdir_p!(cert_dir)

      # Generate self-signed certificate using OpenSSL
      # This requires OpenSSL to be installed
      openssl_cmd = """
      openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout #{key_file} \
        -out #{cert_file} \
        -days 365 \
        -subj "/C=US/ST=Test/L=Test/O=Test/CN=localhost"
      """

      case System.cmd("sh", ["-c", openssl_cmd], stderr_to_stdout: true) do
        {_output, 0} ->
          Logger.info("Generated self-signed certificate for testing")
          {:ok, cert_file, key_file}

        {output, code} ->
          Logger.error("Failed to generate certificate: #{output}")
          {:error, {:openssl_failed, code}}
      end
    end
  end

  @doc """
  Start a pre-configured ALPN scenario.

  ## Scenarios

  - `:mismatch` - Advertises h2 but only supports HTTP/1.1
  - `:no_alpn` - No ALPN support (HTTP/1.1 only)
  - `:h2_only` - Only HTTP/2 over TLS
  - `:http1_only` - Only HTTP/1.1 over TLS with ALPN
  - `:both` - Both protocols with proper ALPN
  """
  def start_scenario(scenario, opts \\ []) do
    port = Keyword.get(opts, :port, 9443)

    scenario_opts =
      case scenario do
        :mismatch ->
          [
            port: port,
            advertise: ["h2", "http/1.1"],
            protocols: [:http1],
            # HTTP/2 will be negotiated via ALPN but server only supports HTTP/1.1
            force: "http/1.1"
          ]

        :no_alpn ->
          [
            port: port,
            advertise: [],
            protocols: [:http1]
          ]

        :h2_only ->
          [
            port: port,
            advertise: ["h2"],
            protocols: [:http2]
          ]

        :http1_only ->
          [
            port: port,
            advertise: ["http/1.1"],
            protocols: [:http1]
          ]

        :both ->
          [
            port: port,
            advertise: ["h2", "http/1.1"],
            protocols: [:http1, :http2]
          ]

        _ ->
          raise ArgumentError, "Unknown scenario: #{inspect(scenario)}"
      end

    # Merge with any override opts
    final_opts = Keyword.merge(scenario_opts, opts)

    start(final_opts)
  end
end
