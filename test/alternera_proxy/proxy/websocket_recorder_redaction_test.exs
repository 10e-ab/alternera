defmodule AlterneraProxy.Proxy.WebSocketRecorderRedactionTest do
  @moduledoc """
  What a WebSocket payload looks like on disk. The recorder applies the
  tenant's REDACTION patterns once, before the preview and the stored form
  are cut — and never the MASKING patterns, which are a display filter (the
  tab and the MCP tool apply them when the payload is shown). Until
  2026-09-25 the recorder ran `DataMasker.mask_body/2` at write time
  instead, so a masked value was gone from storage and the preview still
  carried it.
  """
  # async: false — records through the named WebSocketRecorder singleton and
  # its shared insert buffer.
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias AlterneraProxy.Proxy.WebSocketRecorder
  alias AlterneraProxy.TrafficRepo

  @redacted AlterneraProxy.DataRedactor.redacted_value()
  @mask AlterneraProxy.Settings.default_mask_value()

  setup do
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_body_patterns: [~s("password":\\s*"[^"]*")],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {db_id, session_id} = insert_session!(tenant.id)

    ctx = %{
      session_id: session_id,
      db_id: db_id,
      tenant_id: tenant.id,
      upstream_url: "ws://upstream.test/sock"
    }

    %{tenant: tenant, ctx: ctx, db_id: db_id}
  end

  test "a text payload is stored redacted, in the row and in its preview", %{
    ctx: ctx,
    db_id: db_id
  } do
    payload = ~s({"user": "ann", "password": "hunter2", "card": "4111"})

    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, payload)

    row = await_stored(db_id)

    assert row.payload_text == ~s({"user": "ann", "password": "#{@redacted}", "card": "4111"})
    assert row.payload_preview == row.payload_text
    refute row.payload_text =~ "hunter2"
  end

  test "masking patterns never reach storage", %{ctx: ctx, db_id: db_id} do
    payload = ~s({"card": "4111"})

    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, payload)

    row = await_stored(db_id)

    assert row.payload_text == payload
    refute row.payload_text =~ @mask
    refute row.is_masked
  end

  test "a session's handshake headers, query and URL are stored redacted" do
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_headers: ["authorization"],
        redact_query_params: ["token"]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, %{id: db_id}} =
      WebSocketRecorder.record_session_buffered(%{
        session_id: "redaction-session-#{System.unique_integer([:positive])}",
        tenant_id: tenant.id,
        client_ip: "127.0.0.1",
        client_port: 0,
        upstream_url: "ws://upstream.test/sock?token=abc123&room=1",
        query_params: %{"token" => "abc123", "room" => "1"},
        upstream_host: "upstream.test",
        upstream_port: 80,
        protocol: "ws",
        headers: %{"authorization" => "Bearer abc123", "x-room" => "1"},
        metadata: %{}
      })

    assert_eventually(fn -> assert %{} = session(db_id) end, timeout: 5_000)
    row = session(db_id)

    assert row.headers["authorization"] == @redacted
    assert row.headers["x-room"] == "1"
    assert row.query_params["token"] == @redacted
    assert row.query_params["room"] == "1"
    refute row.upstream_url =~ "abc123"
    assert row.upstream_url =~ "room=1"
  end

  defp session(db_id) do
    TrafficRepo.one(
      from(s in "websocket_sessions",
        where: s.id == type(^db_id, :binary_id),
        select: %{headers: s.headers, query_params: s.query_params, upstream_url: s.upstream_url}
      )
    )
  end

  defp await_stored(db_id) do
    assert_eventually(fn -> assert %{} = stored(db_id) end, timeout: 5_000)
    stored(db_id)
  end

  defp stored(db_id) do
    TrafficRepo.one(
      from(m in "websocket_messages",
        where: m.session_id == type(^db_id, :binary_id),
        select: %{
          payload_text: m.payload_text,
          payload_preview: m.payload_preview,
          is_masked: m.is_masked
        },
        limit: 1
      )
    )
  end

  defp insert_session!(tenant_id) do
    db_id = Uniq.UUID.uuid7()
    session_id = "redaction-test-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    record = %{
      id: Ecto.UUID.dump!(db_id),
      session_id: session_id,
      tenant_id: Ecto.UUID.dump!(tenant_id),
      client_ip: "127.0.0.1",
      client_port: 1234,
      upstream_url: "ws://upstream.test/sock",
      upstream_host: "upstream.test",
      upstream_port: 80,
      protocol: "ws",
      status: "connected",
      headers: %{},
      metadata: %{},
      connected_at: now,
      inserted_at: now,
      updated_at: now
    }

    {1, _} = TrafficRepo.insert_all("websocket_sessions", [record])
    {db_id, session_id}
  end
end
