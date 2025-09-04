defmodule AliveProxy.Test.EchoServer do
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

  # Handle different request paths
  defp handle_request(method, path, conn, body) do
    case {method, path} do
      {_, "/echo"} ->
        build_echo_response(conn, body)

      {"GET", "/echo/headers"} ->
        Enum.into(conn.req_headers, %{})

      {_, "/echo/body"} ->
        %{body: body}

      {"GET", "/delay/" <> ms} ->
        delay = String.to_integer(ms)
        Process.sleep(delay)

        %{
          delayed_ms: delay,
          timestamp: DateTime.utc_now()
        }

      {_, "/error/" <> code} ->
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

        %{
          error: true,
          status: code_int,
          message: Map.get(error_messages, code_int, "Error #{code_int}")
        }

      {_, "/auth-check"} ->
        auth_header = Plug.Conn.get_req_header(conn, "authorization")
        proxy_auth_header = Plug.Conn.get_req_header(conn, "proxy-authorization")

        %{
          has_auth: auth_header != [],
          has_proxy_auth: proxy_auth_header != [],
          auth_header: auth_header,
          proxy_auth_header: proxy_auth_header,
          timestamp: DateTime.utc_now()
        }

      {"GET", "/large/" <> size} ->
        size_kb = String.to_integer(size)
        data = :crypto.strong_rand_bytes(size_kb * 1024) |> Base.encode64()

        %{
          size_kb: size_kb,
          data: data,
          timestamp: DateTime.utc_now()
        }

      {"POST", "/sensitive"} ->
        # Parse JSON body if present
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

      {"GET", "/api/users"} ->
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

        %{
          users: users,
          total: 10,
          page: 1
        }

      {"GET", "/health"} ->
        %{status: "healthy", timestamp: DateTime.utc_now()}

      _ ->
        %{error: "Not found", path: path}
    end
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
