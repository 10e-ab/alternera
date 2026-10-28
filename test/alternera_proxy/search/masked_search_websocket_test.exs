defmodule AlterneraProxy.Search.MaskedSearchWebSocketTest do
  @moduledoc """
  The WebSocket search conditions cannot confirm a value the screen masks.

  `MaskedSearchTest` covers the HTTP exchange filters; the Search page's
  WebSocket Messages and WebSocket Sessions types match the same masked
  forms through their field catalogues: a payload scan with the tenant's
  body patterns cut out, and a whole-URL comparison with the values of
  masked query params blanked. These run the real SQL.
  """
  use AlterneraProxy.DataCase, async: true

  import Ash.Query
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.{WebSocketMessage, WebSocketSession}
  alias AlterneraProxy.Search.{Fields, QueryBuilder}
  alias AlterneraProxy.SettingsCache

  @secret_param "tok-9f8e7d"
  @secret_body "hunter2"
  @url "wss://chat.example.test/live?Token=#{@secret_param}&room=lobby"

  setup do
    tenant =
      create_tenant(%{
        mask_query_params: ["token"],
        mask_body_patterns: [~s("password":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    session = ListFixtures.create_ws_session(tenant, %{upstream_url: @url})

    ListFixtures.create_ws_message(tenant, session, %{
      payload_text: ~s({"password": "#{@secret_body}", "note": "visible-body"}),
      payload_size: 48
    })

    %{tenant: tenant}
  end

  # The URL with the masked param's value blanked, as the search compares it.
  @blanked_url "wss://chat.example.test/live?Token=&room=lobby"

  defp count(resource, catalogue, tenant, field, operator, value) do
    structure = %{
      "conditions" => [%{"field" => field, "operator" => operator, "value" => value}]
    }

    {:ok, query} =
      resource
      |> QueryBuilder.gate_masked_search(tenant.id)
      |> QueryBuilder.build_query(structure, catalogue)

    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    query
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> length()
  end

  defp messages(t, field, op, value),
    do: count(WebSocketMessage, Fields.WebSocketMessage, t, field, op, value)

  defp sessions(t, field, op, value),
    do: count(WebSocketSession, Fields.WebSocketSession, t, field, op, value)

  test "a message payload scan cannot find a masked span", %{tenant: t} do
    assert messages(t, "payload", "contains", @secret_body) == 0
    assert messages(t, "payload", "contains", "visible-body") == 1
    assert messages(t, "payload", "not_contains", @secret_body) == 1
  end

  test "a message's session URL cannot be confirmed by a masked param value", %{tenant: t} do
    assert messages(t, "url", "eq", @url) == 0
    assert messages(t, "url", "eq", @blanked_url) == 1
    assert messages(t, "url", "not_eq", @url) == 1
  end

  test "a session URL cannot be confirmed by a masked param value", %{tenant: t} do
    assert sessions(t, "url", "eq", @url) == 0
    assert sessions(t, "url", "eq", @blanked_url) == 1
    assert sessions(t, "url", "not_eq", @url) == 1
  end

  test "the switch restores matching on the stored values", %{tenant: t} do
    SettingsCache.update_tenant_settings_sync(t.id, %{t | allow_filter_on_masked_data: true})

    assert messages(t, "payload", "contains", @secret_body) == 1
    assert messages(t, "url", "eq", @url) == 1
    assert sessions(t, "url", "eq", @url) == 1
  end
end
