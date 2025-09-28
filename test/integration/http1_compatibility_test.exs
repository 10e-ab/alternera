defmodule ReactiveProxy.Integration.Http1CompatibilityTest do
  use ExUnit.Case, async: false

  # This test requires the proxy server to be running on port 8888
  # Run with: DISABLE_PROXY_SERVER=false mix test test/integration/http1_compatibility_test.exs
  @moduletag :integration

  @proxy_port 8888
  @proxy_url "http://localhost:#{@proxy_port}"

  setup_all do
    # Ensure the Repo is started
    case Process.whereis(ReactiveProxy.Repo) do
      nil ->
        # Repo not started, start it
        {:ok, _} = ReactiveProxy.Repo.start_link()

      _pid ->
        # Repo already running
        :ok
    end

    # Set Ecto sandbox to shared mode for integration tests
    # This allows the proxy server process to access the test database
    :ok = Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :shared)

    # Ensure proxy is running with Mint client enabled
    Application.put_env(:reactive_proxy, :features, use_mint_client: true)

    # Give the proxy time to start if needed
    :timer.sleep(100)

    on_exit(fn ->
      # Reset to default
      Application.put_env(:reactive_proxy, :features, use_mint_client: false)
      # Reset sandbox mode
      :ok = Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :manual)
    end)

    :ok
  end

  describe "HTTP/1.1 method compatibility" do
    test "GET requests work correctly" do
      response = make_proxy_request(:get, "https://httpbin.dev/get")

      assert response.status == 200
      assert is_binary(response.body)

      body_json = Jason.decode!(response.body)
      assert body_json["url"] == "https://httpbin.dev/get"
    end

    test "POST requests with JSON body" do
      body = Jason.encode!(%{test: "data", number: 42})

      response =
        make_proxy_request(
          :post,
          "https://httpbin.dev/post",
          body: body,
          headers: [{"Content-Type", "application/json"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)
      assert body_json["json"] == %{"test" => "data", "number" => 42}
    end

    test "PUT requests work correctly" do
      body = "Updated content"

      response =
        make_proxy_request(
          :put,
          "https://httpbin.dev/put",
          body: body,
          headers: [{"Content-Type", "text/plain"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)
      assert body_json["data"] == body
    end

    test "PATCH requests work correctly" do
      body = Jason.encode!(%{patch: "data"})

      response =
        make_proxy_request(
          :patch,
          "https://httpbin.dev/patch",
          body: body,
          headers: [{"Content-Type", "application/json"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)
      assert body_json["json"] == %{"patch" => "data"}
    end

    test "DELETE requests work correctly" do
      response = make_proxy_request(:delete, "https://httpbin.dev/delete")

      assert response.status == 200
    end

    test "HEAD requests work correctly" do
      response = make_proxy_request(:head, "https://httpbin.dev/get")

      assert response.status == 200
      # HEAD responses should have no body
      assert response.body == "" or is_nil(response.body)
    end
  end

  describe "header handling" do
    test "custom headers are preserved" do
      headers = [
        {"X-Custom-Header", "CustomValue"},
        {"X-Test-Header", "TestValue"},
        {"User-Agent", "MintProxy/1.0"}
      ]

      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/headers",
          headers: headers
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)

      # httpbin echoes back headers
      assert body_json["headers"]["X-Custom-Header"] == ["CustomValue"]
      assert body_json["headers"]["X-Test-Header"] == ["TestValue"]
      assert body_json["headers"]["User-Agent"] == ["MintProxy/1.0"]
    end

    test "response headers are preserved" do
      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/response-headers?Custom-Response=Value123"
        )

      assert response.status == 200

      # Find the custom response header
      header_value = get_header(response.headers, "Custom-Response")
      assert header_value == "Value123"
    end

    test "hop-by-hop headers are handled correctly" do
      # These headers should not be forwarded
      headers = [
        {"Connection", "close"},
        {"Proxy-Connection", "keep-alive"},
        {"Transfer-Encoding", "chunked"},
        {"Upgrade", "websocket"}
      ]

      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/headers",
          headers: headers
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)

      # These headers should not appear in the echoed headers
      refute Map.has_key?(body_json["headers"], "Connection")
      refute Map.has_key?(body_json["headers"], "Proxy-Connection")
      refute Map.has_key?(body_json["headers"], "Transfer-Encoding")
      refute Map.has_key?(body_json["headers"], "Upgrade")
    end
  end

  describe "body handling" do
    test "large binary bodies are handled correctly" do
      # Request 10KB of random bytes
      response = make_proxy_request(:get, "https://httpbin.dev/bytes/10240")

      assert response.status == 200
      assert byte_size(response.body) == 10240
    end

    test "form-encoded bodies work correctly" do
      body = "field1=value1&field2=value2&field3=value%20with%20spaces"

      response =
        make_proxy_request(
          :post,
          "https://httpbin.dev/post",
          body: body,
          headers: [{"Content-Type", "application/x-www-form-urlencoded"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)

      assert body_json["form"] == %{
               "field1" => ["value1"],
               "field2" => ["value2"],
               "field3" => ["value with spaces"]
             }
    end

    test "multipart form data is preserved" do
      boundary = "----WebKitFormBoundary7MA4YWxkTrZu0gW"

      body = """
      ------WebKitFormBoundary7MA4YWxkTrZu0gW
      Content-Disposition: form-data; name="field1"

      value1
      ------WebKitFormBoundary7MA4YWxkTrZu0gW
      Content-Disposition: form-data; name="field2"

      value2
      ------WebKitFormBoundary7MA4YWxkTrZu0gW--
      """

      response =
        make_proxy_request(
          :post,
          "https://httpbin.dev/post",
          body: body,
          headers: [{"Content-Type", "multipart/form-data; boundary=#{boundary}"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)
      assert body_json["form"]["field1"] == ["value1"]
      assert body_json["form"]["field2"] == ["value2"]
    end

    test "streaming/chunked responses work" do
      # httpbin's stream endpoint sends chunked data
      response = make_proxy_request(:get, "https://httpbin.dev/stream/5")

      assert response.status == 200

      # Should receive 5 JSON objects separated by newlines
      lines = String.split(response.body, "\n", trim: true)
      assert length(lines) == 5

      # Each line should be valid JSON
      for line <- lines do
        assert {:ok, json} = Jason.decode(line)
        assert is_map(json)
      end
    end
  end

  describe "status codes and redirects" do
    test "various status codes are preserved" do
      status_codes = [200, 201, 204, 400, 401, 403, 404, 500, 502, 503]

      for code <- status_codes do
        response = make_proxy_request(:get, "https://httpbin.dev/status/#{code}")
        assert response.status == code
      end
    end

    test "redirects are not followed (proxy behavior)" do
      response = make_proxy_request(:get, "https://httpbin.dev/redirect/1")

      # Proxy should return the redirect as-is, not follow it
      assert response.status in [301, 302, 303, 307, 308]
      location_header = get_header(response.headers, "location")
      assert location_header != nil
    end

    test "redirect chain is not followed" do
      response = make_proxy_request(:get, "https://httpbin.dev/redirect/3")

      # Should get first redirect, not the final destination
      assert response.status in [301, 302, 303, 307, 308]
    end
  end

  describe "authentication" do
    test "basic auth headers are preserved" do
      auth = Base.encode64("user:pass")

      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/basic-auth/user/pass",
          headers: [{"Authorization", "Basic #{auth}"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)
      assert body_json["authorized"] == true
      assert body_json["user"] == "user"
    end

    test "bearer token auth is preserved" do
      token = "test-bearer-token-123"

      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/bearer",
          headers: [{"Authorization", "Bearer #{token}"}]
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)
      assert body_json["authenticated"] == true
      assert body_json["token"] == token
    end
  end

  describe "compression handling" do
    test "gzip compressed responses work" do
      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/gzip",
          headers: [{"Accept-Encoding", "gzip"}]
        )

      assert response.status == 200

      # Check if response has gzip encoding header
      content_encoding = get_header(response.headers, "content-encoding")

      # If content is gzipped, decompress it
      decompressed_body =
        if content_encoding == "gzip" do
          :zlib.gunzip(response.body)
        else
          response.body
        end

      body_json = Jason.decode!(decompressed_body)
      assert body_json["gzipped"] == true
    end

    test "deflate compressed responses work" do
      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/deflate",
          headers: [{"Accept-Encoding", "deflate"}]
        )

      assert response.status == 200

      # Check if response has deflate encoding header
      content_encoding = get_header(response.headers, "content-encoding")

      # If content is deflated, decompress it
      decompressed_body =
        if content_encoding == "deflate" do
          :zlib.uncompress(response.body)
        else
          response.body
        end

      body_json = Jason.decode!(decompressed_body)
      assert body_json["deflated"] == true
    end
  end

  describe "error conditions" do
    test "non-existent domain returns error" do
      response = make_proxy_request(:get, "https://non-existent-domain-12345.com/")

      # Should get a proxy error response
      assert response.status in [502, 503, 504]
    end

    test "connection refused returns error" do
      # Assuming nothing is running on port 9999
      response = make_proxy_request(:get, "https://localhost:9999/")

      assert response.status in [502, 503]
    end

    test "timeout handling" do
      # Request a 10-second delay with short timeout
      # The proxy should timeout and return an error
      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/delay/10",
          timeout: 2000
        )

      assert response.status in [408, 504]
    end
  end

  describe "query parameters" do
    test "query strings are preserved" do
      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/get?param1=value1&param2=value2&special=hello%20world"
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)

      assert body_json["args"] == %{
               "param1" => ["value1"],
               "param2" => ["value2"],
               "special" => ["hello world"]
             }
    end

    test "complex query parameters work" do
      response =
        make_proxy_request(
          :get,
          "https://httpbin.dev/get?array[]=1&array[]=2&nested[key]=value"
        )

      assert response.status == 200
      body_json = Jason.decode!(response.body)

      # httpbin's interpretation may vary, but params should be present
      assert map_size(body_json["args"]) > 0
    end
  end

  # Helper functions

  defp make_proxy_request(method, url, opts \\ []) do
    body = Keyword.get(opts, :body, nil)
    headers = Keyword.get(opts, :headers, [])
    timeout = Keyword.get(opts, :timeout, 30_000)

    # Use Req to make request through the proxy
    # Parse proxy URL to get host and port
    %{host: proxy_host, port: proxy_port} = URI.parse(@proxy_url)

    req_opts = [
      connect_options: [
        proxy: {:http, proxy_host, proxy_port, []}
      ],
      body: body,
      headers: headers,
      receive_timeout: timeout,
      # Don't follow redirects - let proxy handle them
      redirect: false,
      # Don't retry - we want to test single request behavior
      retry: false,
      # Don't auto-decode JSON responses - we want raw body
      decode_body: false
    ]

    case apply(Req, method, [url, req_opts]) do
      {:ok, response} ->
        response

      {:error, reason} = error ->
        # Log the actual error for debugging
        IO.puts("Proxy request error: #{inspect(error)}")
        # Convert error to a response-like structure for testing
        %{status: 500, body: inspect(error), headers: []}
    end
  end

  defp get_header(headers, name) do
    name_lower = String.downcase(name)

    case headers do
      headers when is_map(headers) ->
        # For map headers (from Req.Response)
        case Map.get(headers, name_lower) do
          [value | _] -> value
          nil -> nil
        end

      headers when is_list(headers) ->
        # For list of tuples headers
        Enum.find_value(headers, fn {k, v} ->
          if String.downcase(k) == name_lower, do: v
        end)
    end
  end
end
