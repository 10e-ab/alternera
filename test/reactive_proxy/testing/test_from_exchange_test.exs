defmodule ReactiveProxy.Testing.TestFromExchangeTest do
  @moduledoc """
  The default labels a test built from an exchange carries.

  A test created by hand used to carry no labels at all, so it was absent from
  the test list's tree view and from every label filter — while the mock the
  proxy created from the very same call was labelled. `default_labels/2` is the
  one builder both paths use.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.TestFromExchange

  # Every field `params/4` reads, so a test can hand it a plain map.
  defp full_exchange(overrides \\ %{}) do
    %{
      id: "11111111-1111-1111-1111-111111111111",
      method: "GET",
      url: "https://api.example.com/users/123?page=2",
      request_headers: %{"host" => "api.example.com"},
      query_params: %{"page" => "2"},
      request_text_body: nil,
      request_binary_body: nil,
      request_body_file_path: nil,
      request_content_type: nil,
      request_body_size: nil,
      request_storage_type: nil,
      request_is_truncated: false,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_binary_body: nil,
      response_body_file_path: nil,
      response_content_type: "application/json",
      response_body_size: 12,
      response_storage_type: nil,
      response_is_truncated: false,
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      user_agent: "curl/8.4.0",
      requested_at: DateTime.utc_now()
    }
    |> Map.merge(overrides)
  end

  defp exchange(overrides \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        url: "https://api.example.com/users/123?page=2",
        request_headers: %{"host" => "api.example.com"}
      },
      overrides
    )
  end

  describe "default_labels/2" do
    test "labels the host, method and test id" do
      assert TestFromExchange.default_labels(exchange(), "cart-42") == %{
               "host" => "api.example.com",
               "method" => "GET",
               "test-id" => "cart-42"
             }
    end

    test "labels the sequence position, whatever the header's casing" do
      labels =
        exchange(%{request_headers: %{"reactive-proxy-test-seq" => "3"}})
        |> TestFromExchange.default_labels("cart-42")

      assert labels["test-seq"] == "3"
    end

    test "omits the test id when the test carries none" do
      labels = TestFromExchange.default_labels(exchange(), nil)

      refute Map.has_key?(labels, "test-id")
      assert labels["host"] == "api.example.com"
    end

    test "omits a label rather than storing it blank" do
      labels =
        exchange(%{
          method: "",
          url: "/relative/path",
          request_headers: %{"REACTIVE-PROXY-TEST-SEQ" => ""}
        })
        |> TestFromExchange.default_labels("cart-42")

      assert labels == %{"test-id" => "cart-42"}
    end
  end

  describe "params/4 labels" do
    test "labels a test id the request actually sent" do
      params =
        full_exchange(%{
          request_headers: %{"host" => "api.example.com", "reactive-proxy-test-id" => "cart-42"}
        })
        |> TestFromExchange.params(:mock, "tenant-1")

      assert params.labels["test-id"] == "cart-42"
    end

    test "does not label the id it minted for a request that sent none" do
      params = TestFromExchange.params(full_exchange(), :mock, "tenant-1")

      # The minted id is a suggestion to start sending, so it belongs on the
      # condition and the stored request — but as a label it would be unique to
      # this one test, making the `test-id` grouping a node per test.
      refute Map.has_key?(params.labels, "test-id")
      assert params.labels == %{"host" => "api.example.com", "method" => "GET"}

      assert %{"2" => %{"type" => "header", "value" => minted}} = params.conditions
      assert is_binary(minted)
    end
  end
end
