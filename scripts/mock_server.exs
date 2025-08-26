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

  # Echo endpoints (from echo_server.ex)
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
      timestamp: DateTime.utc_now()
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
      message: Map.get(error_messages, code_int, "HTTP #{code_int}")
    }))
  end
  
  # Auth check endpoint
  get "/auth-check" do
    auth_header = get_req_header(conn, "authorization")
    proxy_auth_header = get_req_header(conn, "proxy-authorization")
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      has_auth: auth_header != [],
      has_proxy_auth: proxy_auth_header != [],
      auth_header: auth_header,
      proxy_auth_header: proxy_auth_header,
      timestamp: DateTime.utc_now()
    }))
  end
  
  # Large response endpoint
  get "/large/:size" do
    size_kb = String.to_integer(size)
    data = :crypto.strong_rand_bytes(size_kb * 1024) |> Base.encode64()
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      size_kb: size_kb,
      data: data,
      timestamp: DateTime.utc_now()
    }))
  end
  
  # Sensitive data endpoint
  post "/sensitive" do
    body = conn.body_params
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      received: body,
      contains_api_key: Map.has_key?(body, "api_key"),
      contains_password: Map.has_key?(body, "password"),
      contains_token: Map.has_key?(body, "token"),
      timestamp: DateTime.utc_now()
    }))
  end
  
  # API endpoint with sensitive data
  get "/api/users" do
    users = Enum.map(1..10, fn i ->
      %{
        id: i,
        name: "User #{i}",
        email: "user#{i}@example.com",
        api_key: "sk_test_#{:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)}",
        created_at: DateTime.utc_now()
      }
    end)
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      users: users,
      total: 10,
      page: 1
    }))
  end
  
  # Health check
  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      status: "healthy",
      timestamp: DateTime.utc_now()
    }))
  end
  
  # Original mock server endpoints (keeping for backward compatibility)
  get "/fast" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Fast response",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/slow" do
    Process.sleep(500)
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Slow response",
      delay: "500ms",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/json" do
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
      }
    }
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  get "/large" do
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
  
  # httpbin compatibility endpoints for integration tests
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
      headers: Enum.into(conn.req_headers, %{})
    }))
  end
  
  # Default 404 handler
  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{
      error: "Not found",
      path: conn.request_path,
      method: conn.method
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
    
    # Try to get the parsed body from conn.body_params first (if Plug.Parsers parsed it)
    # Otherwise, parse JSON body if present and content-type is JSON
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
  @port 9999
  
  def start do
    IO.puts("🚀 Starting combined mock/echo server on port #{@port}...")
    IO.puts("📝 Available endpoints:")
    IO.puts("  - Echo: /echo, /get, /post, /put, /patch, /delete")
    IO.puts("  - Headers: /headers, /echo/headers")
    IO.puts("  - Status codes: /status/:code")
    IO.puts("  - Delays: /delay/:ms")
    IO.puts("  - Auth check: /auth-check")
    IO.puts("  - Large responses: /large/:size_kb")
    IO.puts("  - JSON data: /json, /api/users")
    IO.puts("  - Health: /health")
    IO.puts("")
    
    bandit_options = [
      port: @port,
      plug: MockServer.Router,
      thousand_island_options: [
        num_acceptors: 100
      ]
    ]
    
    case Bandit.start_link(bandit_options) do
      {:ok, pid} ->
        IO.puts("✅ Mock server running on http://localhost:#{@port}")
        {:ok, pid}
      {:error, reason} ->
        IO.puts("❌ Failed to start server: #{inspect(reason)}")
        {:error, reason}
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