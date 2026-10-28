defmodule AlterneraProxy.Proxy.HttpExchangeRecorderTest do
  # The async commit_fn spawned by build_and_record_async writes to the DB on
  # an unlinked Task (caught + logged on failure); we assert only on the
  # synchronously-returned thin view, so no sandbox is needed.
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HttpExchangeRecorder
  alias AlterneraProxy.Proxy.Response

  defp prepared_request do
    %{
      record_id: Uniq.UUID.uuid7(),
      tenant_id: "00000000-0000-0000-0000-000000000000",
      method: "GET",
      url: "https://api.example.com/x",
      headers: %{},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: nil,
      requested_at: DateTime.utc_now(),
      auth_method: nil,
      auth_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      proxy_user_id: nil,
      inbound_connection_id: nil,
      body: nil,
      original_body_size: nil
    }
  end

  describe "build_and_record_async/4 thin view storage type" do
    test "stamps :inline_text for an inline text response body" do
      body = ~s({"ok":true})

      response = %Response{
        status: 200,
        headers: %{"content-type" => "application/json"},
        body: body,
        private: %{}
      }

      assert {:ok, view} =
               HttpExchangeRecorder.build_and_record_async(prepared_request(), response, 1_000)

      # Regression: previously hardcoded nil, which made auto-mock UPDATE carry
      # nil into the mock and serve an empty body.
      assert view.response_storage_type == :inline_text
      assert view.response_text_body == body
    end

    test "stamps :inline_binary for a binary response body" do
      body = <<0, 1, 2, 3, 255>>

      response = %Response{
        status: 200,
        headers: %{"content-type" => "application/octet-stream"},
        body: body,
        private: %{}
      }

      assert {:ok, view} =
               HttpExchangeRecorder.build_and_record_async(prepared_request(), response, 1_000)

      assert view.response_storage_type == :inline_binary
      assert view.response_binary_body == body
    end

    test "leaves storage type nil for an empty response body" do
      response = %Response{
        status: 204,
        headers: %{},
        body: "",
        private: %{}
      }

      assert {:ok, view} =
               HttpExchangeRecorder.build_and_record_async(prepared_request(), response, 1_000)

      assert is_nil(view.response_storage_type)
    end
  end
end
