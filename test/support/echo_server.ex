defmodule AlterneraProxy.Test.EchoServer do
  @moduledoc """
  A simple HTTP echo server for integration testing.
  Uses Bandit which is already included in the project dependencies.
  """

  require Logger

  def start_link(opts \\ []) do
    port = Keyword.get(opts, :port, 9999)

    Logger.info("Starting EchoServer on port #{port}")

    # Check if a server is already running on this port
    case :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true]) do
      {:ok, socket} ->
        # Port is free, close the test socket and start Bandit
        :gen_tcp.close(socket)

        # Start a simple Bandit server with a basic handler
        Bandit.start_link(
          plug: __MODULE__,
          port: port,
          scheme: :http
        )

      {:error, :eaddrinuse} ->
        # Port is already in use, assume echo server is running
        Logger.info("Port #{port} already in use, assuming echo server is running")
        {:error, {:already_started, self()}}
    end
  end

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 500
    }
  end

  # Plug callbacks
  def init(opts), do: opts

  def call(conn, _opts) do
    conn = Plug.Conn.fetch_query_params(conn)
    {:ok, body, conn} = Plug.Conn.read_body(conn)

    response = handle_request(conn.method, conn.request_path, conn, body)

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(response))
  end

  # Handle different request paths using function clause dispatch
  defp handle_request(_method, "/echo", conn, body), do: build_echo_response(conn, body)
  defp handle_request("GET", "/echo/headers", conn, _body), do: Enum.into(conn.req_headers, %{})
  defp handle_request(_method, "/echo/body", _conn, body), do: %{body: body}

  defp handle_request("GET", "/delay/" <> ms, _conn, _body) do
    delay = String.to_integer(ms)
    Process.sleep(delay)
    %{delayed_ms: delay, timestamp: DateTime.utc_now()}
  end

  defp handle_request(_method, "/error/" <> code, _conn, _body) do
    build_error_response(String.to_integer(code))
  end

  defp handle_request(_method, "/auth-check", conn, _body) do
    build_auth_check_response(conn)
  end

  defp handle_request("GET", "/large/" <> size, _conn, _body) do
    build_large_response(String.to_integer(size))
  end

  defp handle_request("POST", "/sensitive", _conn, body) do
    build_sensitive_response(body)
  end

  defp handle_request("GET", "/api/users", _conn, _body), do: build_users_response()

  defp handle_request("GET", "/health", _conn, _body),
    do: %{status: "healthy", timestamp: DateTime.utc_now()}

  defp handle_request(_method, path, _conn, _body), do: %{error: "Not found", path: path}

  @error_messages %{
    400 => "Bad Request",
    401 => "Unauthorized",
    403 => "Forbidden",
    404 => "Not Found",
    500 => "Internal Server Error",
    502 => "Bad Gateway",
    503 => "Service Unavailable"
  }

  defp build_error_response(code_int) do
    %{
      error: true,
      status: code_int,
      message: Map.get(@error_messages, code_int, "Error #{code_int}")
    }
  end

  defp build_auth_check_response(conn) do
    auth_header = Plug.Conn.get_req_header(conn, "authorization")
    proxy_auth_header = Plug.Conn.get_req_header(conn, "proxy-authorization")

    %{
      has_auth: auth_header != [],
      has_proxy_auth: proxy_auth_header != [],
      auth_header: auth_header,
      proxy_auth_header: proxy_auth_header,
      timestamp: DateTime.utc_now()
    }
  end

  defp build_large_response(size_kb) do
    data = :crypto.strong_rand_bytes(size_kb * 1024) |> Base.encode64()
    %{size_kb: size_kb, data: data, timestamp: DateTime.utc_now()}
  end

  defp build_sensitive_response(body) do
    parsed_body =
      try do
        Jason.decode!(body)
      rescue
        _ -> %{}
      end

    %{
      received: parsed_body,
      contains_api_key: Map.has_key?(parsed_body, "api_key"),
      contains_password: Map.has_key?(parsed_body, "password"),
      contains_token: Map.has_key?(parsed_body, "token"),
      timestamp: DateTime.utc_now()
    }
  end

  defp build_users_response do
    users =
      Enum.map(1..10, fn i ->
        %{
          id: i,
          name: "User #{i}",
          email: "user#{i}@example.com",
          api_key: "sk_test_#{:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)}",
          created_at: DateTime.utc_now()
        }
      end)

    %{users: users, total: 10, page: 1}
  end

  defp build_echo_response(conn, body) do
    %{
      method: conn.method,
      path: conn.request_path,
      query_string: conn.query_string,
      headers: Enum.into(conn.req_headers, %{}),
      body: body,
      params: conn.params,
      remote_ip: format_ip(conn.remote_ip),
      timestamp: DateTime.utc_now()
    }
  end

  defp format_ip({a, b, c, d}), do: "#{a}.#{b}.#{c}.#{d}"
  defp format_ip(ip), do: to_string(ip)
end
