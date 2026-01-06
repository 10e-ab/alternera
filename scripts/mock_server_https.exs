#!/usr/bin/env elixir

Mix.install([
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:jason, "~> 1.4"},
  {:x509, "~> 0.8"}
])

defmodule MockServer.CertGenerator do
  @moduledoc """
  Generates self-signed certificates for the HTTPS mock server.
  """

  @cert_dir "priv/mock_server_certs"
  @key_file "server.key"
  @cert_file "server.crt"

  def ensure_certs do
    # Use absolute paths - Bandit requires this for SSL certs
    base_dir = Path.expand(@cert_dir)
    cert_path = Path.join(base_dir, @cert_file)
    key_path = Path.join(base_dir, @key_file)

    if File.exists?(cert_path) and File.exists?(key_path) do
      IO.puts("📜 Using existing certificates from #{@cert_dir}")
      {:ok, key_path, cert_path}
    else
      generate_certs()
    end
  end

  defp generate_certs do
    IO.puts("🔐 Generating self-signed certificates...")

    # Create directory with absolute path
    base_dir = Path.expand(@cert_dir)
    File.mkdir_p!(base_dir)

    # Generate private key
    private_key = X509.PrivateKey.new_rsa(2048)

    # Generate self-signed certificate (pass private key, not public key)
    cert =
      X509.Certificate.self_signed(
        private_key,
        "/CN=localhost/O=MockServer",
        validity: 365 * 2,
        extensions: [
          subject_alt_name: X509.Certificate.Extension.subject_alt_name([
            "localhost",
            "127.0.0.1",
            "::1"
          ])
        ]
      )

    # Write key file (use absolute path)
    key_path = Path.join(base_dir, @key_file)
    key_pem = X509.PrivateKey.to_pem(private_key)
    File.write!(key_path, key_pem)

    # Write cert file (use absolute path)
    cert_path = Path.join(base_dir, @cert_file)
    cert_pem = X509.Certificate.to_pem(cert)
    File.write!(cert_path, cert_pem)

    IO.puts("✅ Certificates generated in #{base_dir}")
    {:ok, key_path, cert_path}
  end
end

defmodule MockServer.Router do
  use Plug.Router

  plug :match
  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason
  plug :dispatch

  # Echo endpoints
  match "/echo", to: :echo_handler
  get "/echo/headers", to: :echo_headers
  match "/echo/body", to: :echo_body

  # Delay endpoint
  get "/delay/:ms" do
    delay = String.to_integer(ms)
    Process.sleep(delay)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      delayed_ms: delay,
      timestamp: DateTime.utc_now(),
      protocol: "https"
    }))
  end

  # Error simulation endpoints
  get "/status/:code" do
    code_int = String.to_integer(code)
    error_messages = %{
      400 => "Bad Request",
      401 => "Unauthorized",
      403 => "Forbidden",
      404 => "Not Found",
      500 => "Internal Server Error",
      502 => "Bad Gateway",
      503 => "Service Unavailable"
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(code_int, Jason.encode!(%{
      error: code_int >= 400,
      status: code_int,
      message: Map.get(error_messages, code_int, "HTTP #{code_int}"),
      protocol: "https"
    }))
  end

  # Health check
  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      status: "healthy",
      protocol: "https",
      timestamp: DateTime.utc_now()
    }))
  end

  # Load test endpoints
  get "/fast" do
    Process.sleep(20)
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Fast response",
      protocol: "https",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/slow" do
    Process.sleep(300)
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Slow response",
      delay: "500ms",
      protocol: "https",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/json" do
    Process.sleep(50)
    body = %{
      users: Enum.map(1..10, fn i ->
        %{
          id: i,
          name: "User #{i}",
          email: "user#{i}@example.com",
          created_at: DateTime.utc_now()
        }
      end),
      pagination: %{
        page: 1,
        per_page: 10,
        total: 10
      },
      protocol: "https"
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  get "/large" do
    Process.sleep(70)
    large_data = Enum.map(1..100, fn i ->
      %{
        id: i,
        data: String.duplicate("x", 100),
        timestamp: DateTime.utc_now()
      }
    end)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(large_data))
  end

  # httpbin compatibility endpoints
  get "/get" do
    handle_echo_request(conn)
  end

  post "/post" do
    handle_echo_request(conn)
  end

  put "/put" do
    handle_echo_request(conn)
  end

  patch "/patch" do
    handle_echo_request(conn)
  end

  delete "/delete" do
    handle_echo_request(conn)
  end

  get "/headers" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      headers: Enum.into(conn.req_headers, %{}),
      protocol: "https"
    }))
  end

  # Default 404 handler
  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{
      error: "Not found",
      path: conn.request_path,
      method: conn.method,
      protocol: "https"
    }))
  end

  # Handler functions
  def echo_handler(conn, _opts) do
    handle_echo_request(conn)
  end

  def echo_headers(conn, _opts) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(Enum.into(conn.req_headers, %{})))
  end

  def echo_body(conn, _opts) do
    {:ok, body, conn} = read_body(conn)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{body: body}))
  end

  defp handle_echo_request(conn) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_body(conn)

    parsed_body = cond do
      Map.has_key?(conn, :body_params) && map_size(conn.body_params) > 0 ->
        conn.body_params
      true ->
        case get_req_header(conn, "content-type") do
          ["application/json" <> _] ->
            case Jason.decode(body) do
              {:ok, decoded} -> decoded
              _ -> body
            end
          _ -> body
        end
    end

    response = %{
      method: conn.method,
      url: "https://#{conn.host}:#{conn.port}#{conn.request_path}",
      path: conn.request_path,
      query_string: conn.query_string,
      args: conn.params,
      headers: Enum.into(conn.req_headers, %{}),
      data: if(is_binary(body) && body != "", do: body, else: ""),
      json: if(is_map(parsed_body) && !is_binary(parsed_body), do: parsed_body, else: nil),
      origin: format_ip(conn.remote_ip),
      protocol: "https",
      timestamp: DateTime.utc_now()
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  defp format_ip({a, b, c, d}), do: "#{a}.#{b}.#{c}.#{d}"
  defp format_ip(ip), do: to_string(ip)
end

defmodule MockServer do
  @base_port 9443
  @num_ports 100

  def start do
    IO.puts("🚀 Starting HTTPS mock servers on ports #{@base_port}-#{@base_port + @num_ports - 1}...")

    case MockServer.CertGenerator.ensure_certs() do
      {:ok, key_path, cert_path} ->
        start_servers(key_path, cert_path)
      {:error, reason} ->
        IO.puts("❌ Failed to generate certificates: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp start_servers(key_path, cert_path) do
    IO.puts("📝 Available endpoints:")
    IO.puts("  - Echo: /echo, /get, /post, /put, /patch, /delete")
    IO.puts("  - Headers: /headers, /echo/headers")
    IO.puts("  - Status codes: /status/:code")
    IO.puts("  - Delays: /delay/:ms")
    IO.puts("  - Load test: /fast, /slow, /json, /large")
    IO.puts("  - Health: /health")
    IO.puts("")

    results =
      Enum.map(0..(@num_ports - 1), fn offset ->
        port = @base_port + offset
        start_server(port, key_path, cert_path)
      end)

    successes = Enum.filter(results, fn {status, _} -> status == :ok end)
    failures = Enum.filter(results, fn {status, _} -> status == :error end)

    IO.puts("")
    IO.puts("✅ Started #{length(successes)} servers successfully")

    if length(failures) > 0 do
      IO.puts("❌ Failed to start #{length(failures)} servers")
    end

    IO.puts("⚠️  Note: Using self-signed certificate - use -k with curl")

    if length(successes) > 0 do
      {:ok, successes}
    else
      {:error, :no_servers_started}
    end
  end

  defp start_server(port, key_path, cert_path) do
    bandit_options = [
      port: port,
      plug: MockServer.Router,
      scheme: :https,
      certfile: cert_path,
      keyfile: key_path,
      thousand_island_options: [
        num_acceptors: 100
      ]
    ]

    case Bandit.start_link(bandit_options) do
      {:ok, pid} ->
        IO.puts("  ✓ Port #{port} ready")
        {:ok, {port, pid}}
      {:error, reason} ->
        IO.puts("  ✗ Port #{port} failed: #{inspect(reason)}")
        {:error, {port, reason}}
    end
  end

  def keep_alive do
    Process.sleep(:infinity)
  end
end

# Start the server
case MockServer.start() do
  {:ok, _pid} ->
    MockServer.keep_alive()
  {:error, _reason} ->
    System.halt(1)
end
