#!/usr/bin/env elixir

Mix.install([
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:jason, "~> 1.4"}
])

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
      protocol: "http"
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
      protocol: "http"
    }))
  end

  # Health check
  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      status: "healthy",
      protocol: "http",
      timestamp: DateTime.utc_now()
    }))
  end

  # Load test endpoints (matching HTTPS version timing)
  get "/fast" do
    Process.sleep(20)
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Fast response",
      protocol: "http",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/slow" do
    Process.sleep(300)
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Slow response",
      delay: "300ms",
      protocol: "http",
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
      protocol: "http"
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
      protocol: "http"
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
      protocol: "http"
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
      url: "http://#{conn.host}:#{conn.port}#{conn.request_path}",
      path: conn.request_path,
      query_string: conn.query_string,
      args: conn.params,
      headers: Enum.into(conn.req_headers, %{}),
      data: if(is_binary(body) && body != "", do: body, else: ""),
      json: if(is_map(parsed_body) && !is_binary(parsed_body), do: parsed_body, else: nil),
      origin: format_ip(conn.remote_ip),
      protocol: "http",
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
  @base_port 9999
  @num_ports 100

  def start do
    IO.puts("🚀 Starting HTTP mock servers on ports #{@base_port}-#{@base_port + @num_ports - 1}...")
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
        start_server(port)
      end)

    successes = Enum.filter(results, fn {status, _} -> status == :ok end)
    failures = Enum.filter(results, fn {status, _} -> status == :error end)

    IO.puts("")
    IO.puts("✅ Started #{length(successes)} servers successfully")

    if length(failures) > 0 do
      IO.puts("❌ Failed to start #{length(failures)} servers")
    end

    if length(successes) > 0 do
      {:ok, successes}
    else
      {:error, :no_servers_started}
    end
  end

  defp start_server(port) do
    bandit_options = [
      port: port,
      plug: MockServer.Router,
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
