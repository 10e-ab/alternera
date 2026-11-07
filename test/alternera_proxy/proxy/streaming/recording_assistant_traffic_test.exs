defmodule AlterneraProxy.Proxy.Streaming.RecordingAssistantTrafficTest do
  @moduledoc """
  The assistant's own model call (`AlterneraProxy.AssistantTraffic`, said
  by `ctx.assistant_traffic`, which its internal token carries) is recorded
  with the marker header and with its API key redacted, whatever the
  tenant's redaction lists say: on a tenant with redaction off (the
  default), and on one whose lists name other headers only. A marker a
  client sent itself is not recorded.
  """

  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.AssistantTraffic
  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  @api_key "sk-test-not-a-real-key-1234567890"

  defp record(tenant_id, extra_headers, ctx \\ %{}) do
    Recording.start_stream(
      request_headers:
        [
          {":method", "POST"},
          {":scheme", "https"},
          {":authority", "model.example.test"},
          {":path", "/v1/messages"},
          {"content-type", "application/json"},
          {"x-api-key", @api_key},
          {"authorization", "Bearer " <> @api_key}
        ] ++ extra_headers,
      on_overflow: :truncate,
      tenant_id: tenant_id,
      url: "https://model.example.test/v1/messages"
    )
    |> Recording.capture_request_data(~s({"model":"m","messages":[]}))
    |> Recording.capture_response_headers([{":status", "200"}, {"content-type", "text/plain"}])
    |> Recording.capture_response_data("ok")
    |> Recording.emit(
      Map.merge(
        %{tenant_id: tenant_id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"},
        ctx
      )
    )
  end

  defp stored_headers(record_id, attempts \\ 100) do
    case TrafficRepo.query("SELECT request_headers FROM http_exchanges WHERE id = $1", [
           Ecto.UUID.dump!(record_id)
         ]) do
      {:ok, %{rows: [[headers]]}} ->
        headers

      _ when attempts > 0 ->
        Process.sleep(20)
        stored_headers(record_id, attempts - 1)

      other ->
        flunk("no row for #{record_id}: #{inspect(other)}")
    end
  end

  for {label, tenant_attrs} <- [
        {"with redaction off", %{}},
        {"with lists that name other headers",
         %{redaction_enabled: true, redact_headers: ["cookie"]}}
      ] do
    test "a marked call is stored with its keys redacted, #{label}" do
      tenant = create_tenant(unquote(Macro.escape(tenant_attrs)))
      assert {:ok, view} = record(tenant.id, [], %{assistant_traffic: true})

      headers = stored_headers(view.id)

      refute inspect(headers) =~ @api_key
      assert headers["x-api-key"] == DataRedactor.redacted_value()
      assert headers["authorization"] == DataRedactor.redacted_value()
      # The marker is recorded: it is how the exchange is told apart.
      assert AssistantTraffic.marked?(headers)
      refute inspect(view) =~ @api_key
    end
  end

  test "a marker the client sent is dropped, in any case, and the key kept" do
    tenant = create_tenant()

    assert {:ok, view} =
             record(tenant.id, [
               {"Alternera-Assistant-Traffic", "1"},
               {"alternera-assistant-traffic", "1"}
             ])

    headers = stored_headers(view.id)
    refute AssistantTraffic.marked?(headers)
    assert headers["x-api-key"] == @api_key
  end

  test "an unmarked call keeps its headers as the tenant's settings leave them" do
    tenant = create_tenant()
    assert {:ok, view} = record(tenant.id, [])

    assert stored_headers(view.id)["x-api-key"] == @api_key
  end

  test "DataRedactor redacts the keys of a marked request in any case" do
    headers = %{
      "Alternera-Assistant-Traffic" => "1",
      "X-Api-Key" => @api_key,
      "Api-Key" => @api_key,
      "user-agent" => "mint"
    }

    redacted = DataRedactor.redact_headers(headers, nil)

    assert redacted["X-Api-Key"] == DataRedactor.redacted_value()
    assert redacted["Api-Key"] == DataRedactor.redacted_value()
    assert redacted["user-agent"] == "mint"
  end
end
