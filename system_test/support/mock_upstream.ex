defmodule AlterneraProxy.SystemTest.MockUpstream do
  @moduledoc """
  TestServer-based mock upstream server helpers for system tests.

  Provides convenient functions to configure TestServer mock servers
  for common testing scenarios.
  """

  @doc """
  Setup a mock response for a specific path and method.

  ## Examples

      setup_mock_response("GET", "/api/users", 200, [], ~s([{"id": 1}]))

      setup_mock_response("POST", "/api/users", 201,
        [{"location", "/api/users/1"}],
        ~s({"id": 1, "name": "Test"})
      )
  """
  def setup_mock_response(method, path, status, headers \\ [], body \\ "") do
    via = method |> String.downcase() |> String.to_atom()

    TestServer.add(path,
      via: via,
      to: fn conn ->
        conn =
          Enum.reduce(headers, conn, fn {name, value}, acc ->
            Plug.Conn.put_resp_header(acc, name, value)
          end)

        Plug.Conn.send_resp(conn, status, body)
      end
    )
  end

  @doc """
  Setup an echo endpoint that returns request details.

  The response body will be a JSON object containing:
  - method: HTTP method
  - path: Request path
  - query_params: Query parameters as object
  - headers: Request headers as object
  - body: Request body as string

  ## Examples

      setup_echo_endpoint("/echo")
      response = make_proxy_request(to: test_url("/echo?foo=bar"))
      assert response.body["query_params"]["foo"] == "bar"
  """
  def setup_echo_endpoint(path \\ "/echo") do
    TestServer.add(path,
      to: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        response =
          Jason.encode!(%{
            method: conn.method,
            path: conn.request_path,
            query_params: conn.query_params,
            headers: Map.new(conn.req_headers),
            body: body
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, response)
      end
    )
  end

  @doc """
  Setup an endpoint that returns a specific status code.

  Useful for testing error handling.

  ## Examples

      setup_status_endpoint("/not-found", 404)
      setup_status_endpoint("/error", 500, "Internal Server Error")
  """
  def setup_status_endpoint(path, status, body \\ nil) do
    body = if body == nil, do: status_message(status), else: body

    TestServer.add(path,
      to: fn conn ->
        Plug.Conn.send_resp(conn, status, body)
      end
    )
  end

  defp status_message(200), do: "OK"
  defp status_message(201), do: "Created"
  defp status_message(204), do: ""
  defp status_message(301), do: "Moved Permanently"
  defp status_message(302), do: "Found"
  defp status_message(400), do: "Bad Request"
  defp status_message(401), do: "Unauthorized"
  defp status_message(403), do: "Forbidden"
  defp status_message(404), do: "Not Found"
  defp status_message(500), do: "Internal Server Error"
  defp status_message(502), do: "Bad Gateway"
  defp status_message(503), do: "Service Unavailable"
  defp status_message(_), do: ""

  @doc """
  Setup an endpoint that delays before responding.

  ## Examples

      setup_delay_endpoint("/slow", 500)  # 500ms delay
  """
  def setup_delay_endpoint(path, delay_ms, status \\ 200, body \\ "OK") do
    TestServer.add(path,
      to: fn conn ->
        Process.sleep(delay_ms)
        Plug.Conn.send_resp(conn, status, body)
      end
    )
  end

  @doc """
  Setup an endpoint that returns a large response body.

  ## Examples

      # Returns 100KB of data
      setup_large_response("/large", 100)
  """
  def setup_large_response(path, size_kb, content_type \\ "text/plain") do
    body = String.duplicate("x", size_kb * 1024)

    TestServer.add(path,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type(content_type)
        |> Plug.Conn.send_resp(200, body)
      end
    )
  end

  @doc """
  Setup an endpoint that returns JSON data.

  ## Examples

      setup_json_endpoint("/api/user", %{id: 1, name: "Test"})
  """
  def setup_json_endpoint(path, data, status \\ 200) do
    body = Jason.encode!(data)

    TestServer.add(path,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, body)
      end
    )
  end

  @doc """
  Setup an endpoint that returns specific headers.

  ## Examples

      setup_headers_endpoint("/headers", [
        {"X-Custom-Header", "custom-value"},
        {"Set-Cookie", "session=abc123"}
      ])
  """
  def setup_headers_endpoint(path, headers, status \\ 200, body \\ "OK") do
    TestServer.add(path,
      to: fn conn ->
        conn =
          Enum.reduce(headers, conn, fn {name, value}, acc ->
            Plug.Conn.put_resp_header(acc, name, value)
          end)

        Plug.Conn.send_resp(conn, status, body)
      end
    )
  end

  @doc """
  Setup an endpoint that redirects to another URL.

  ## Examples

      setup_redirect_endpoint("/old", "/new", 301)
  """
  def setup_redirect_endpoint(from_path, to_path, status \\ 302) do
    TestServer.add(from_path,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", to_path)
        |> Plug.Conn.send_resp(status, "")
      end
    )
  end

  @doc """
  Setup an endpoint that returns binary data.

  ## Examples

      binary_data = :crypto.strong_rand_bytes(1024)
      setup_binary_endpoint("/binary", binary_data, "application/octet-stream")
  """
  def setup_binary_endpoint(path, binary_data, content_type \\ "application/octet-stream") do
    TestServer.add(path,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type(content_type)
        |> Plug.Conn.send_resp(200, binary_data)
      end
    )
  end

  @doc """
  Setup an endpoint that verifies the request and returns a response.

  The verify function receives the conn and should return :ok or {:error, reason}.

  ## Examples

      setup_verify_endpoint("/api/submit", fn conn ->
        if conn.method == "POST" and get_req_header(conn, "content-type") == ["application/json"] do
          :ok
        else
          {:error, "Expected POST with JSON content type"}
        end
      end, 201, ~s({"status": "created"}))
  """
  def setup_verify_endpoint(path, verify_fn, success_status \\ 200, success_body \\ "OK") do
    TestServer.add(path,
      to: fn conn ->
        case verify_fn.(conn) do
          :ok ->
            Plug.Conn.send_resp(conn, success_status, success_body)

          {:error, reason} ->
            Plug.Conn.send_resp(conn, 400, "Verification failed: #{reason}")
        end
      end
    )
  end

  @doc """
  Setup an endpoint that captures requests for later verification.

  Returns an agent that stores captured requests.

  ## Examples

      {:ok, captured} = setup_capture_endpoint("/api/events")
      make_proxy_request(to: test_url("/api/events"), method: :post, body: "event1")
      make_proxy_request(to: test_url("/api/events"), method: :post, body: "event2")
      requests = Agent.get(captured, & &1)
      assert length(requests) == 2
  """
  def setup_capture_endpoint(path, response_status \\ 200, response_body \\ "OK") do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    TestServer.add(path,
      to: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        request = %{
          method: conn.method,
          path: conn.request_path,
          query_params: conn.query_params,
          headers: Map.new(conn.req_headers),
          body: body,
          timestamp: DateTime.utc_now()
        }

        Agent.update(agent, fn requests -> [request | requests] end)
        Plug.Conn.send_resp(conn, response_status, response_body)
      end
    )

    {:ok, agent}
  end

  @doc """
  Build a URL for the TestServer.
  """
  def test_url(path \\ "/") do
    TestServer.url(path)
  end
end
