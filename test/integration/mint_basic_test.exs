defmodule ReactiveProxy.Integration.MintBasicTest do
  use ExUnit.Case, async: true

  # Tests Mint HTTP client with local EchoServer (no external network calls)
  @moduletag :integration

  alias ReactiveProxy.Proxy.HttpClientAdapter
  alias ReactiveProxy.Test.EchoServer

  @echo_port 9998

  setup_all do
    # Start local echo server for testing
    case EchoServer.start_link(port: @echo_port) do
      {:ok, pid} -> {:ok, echo_pid: pid}
      {:error, {:already_started, _}} -> :ok
      {:error, _} = error -> error
    end
  end

  describe "basic Mint client functionality" do
    test "HttpClientAdapter can make a simple GET request" do
      # Use local echo server instead of external network
      url = "http://localhost:#{@echo_port}/echo"

      result =
        HttpClientAdapter.request(
          :get,
          url,
          [],
          nil,
          timeout: 5_000
        )

      assert {:ok, response} = result
      assert response.status == 200
      assert is_binary(response.body)

      # Verify echo response contains expected fields
      body = Jason.decode!(response.body)
      assert body["method"] == "GET"
      assert body["path"] == "/echo"
    end

    test "HttpClientAdapter can make a POST request with body" do
      url = "http://localhost:#{@echo_port}/echo"
      body = Jason.encode!(%{test: "data"})

      result =
        HttpClientAdapter.request(
          :post,
          url,
          [{"content-type", "application/json"}],
          body,
          timeout: 5_000
        )

      assert {:ok, response} = result
      assert response.status == 200

      response_body = Jason.decode!(response.body)
      assert response_body["method"] == "POST"
      assert response_body["body"] == body
    end

    test "HttpClientAdapter handles health endpoint" do
      url = "http://localhost:#{@echo_port}/health"

      result =
        HttpClientAdapter.request(
          :get,
          url,
          [],
          nil,
          timeout: 5_000
        )

      assert {:ok, response} = result
      assert response.status == 200

      body = Jason.decode!(response.body)
      assert body["status"] == "healthy"
    end
  end
end
