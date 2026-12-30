defmodule Alternera.Proxy.WebSocketRecorderRedactionTest do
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
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias Alternera.Proxy.WebSocketFrameRecorder
  alias Alternera.Proxy.WebSocketRecorder
  alias Alternera.TrafficRepo

  @redacted Alternera.DataRedactor.redacted_value()
  @mask Alternera.Settings.default_mask_value()

  setup do
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_body_patterns: [~s("password":\\s*"[^"]*")],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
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

  # One byte outside the printable set (SignalR ends every message with
  # 0x1E), or a capture prefix cut inside a multi-byte character, used to
  # switch redaction off for the whole message.
  for {name, payload} <- [
        {"a trailing 0x1E", ~s({"password": "hunter2"}\x1E)},
        {"an embedded NUL", ~s({"a": 1,\0 "password": "hunter2"})},
        {"a multi-byte character cut at the end", ~s({"password": "hunter2", "n": "\xC3)}
      ] do
    test "a payload with #{name} is stored redacted", %{ctx: ctx, db_id: db_id} do
      payload = unquote(payload)
      refute String.printable?(payload)

      :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, payload)

      row = await_stored(db_id)
      stored = row.payload_text || row.payload_binary

      assert stored =~ @redacted
      refute stored =~ "hunter2"
      refute (row.payload_preview || "") =~ "hunter2"
    end
  end

  # Masking on display works on the text columns: a text frame filed as
  # binary was shown whole to a reader who sees the tenant's values masked.
  describe "a text frame is stored as text" do
    test "whatever control characters it holds", %{ctx: ctx, db_id: db_id} do
      payload = ~s({"type":1,"card": "4111"}\x1E)
      :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, payload)

      row = await_stored(db_id)
      assert row.payload_text == payload
      assert row.payload_binary == nil
      assert row.payload_preview == payload
    end

    test "cut on a whole character when only its start is kept", %{ctx: ctx, db_id: db_id} do
      :ok =
        WebSocketRecorder.record_message(ctx, :client_to_server, :text, "åä\xC3", %{
          truncated?: true,
          total_size: 900
        })

      row = await_stored(db_id)
      assert row.payload_text == "åä"
      assert row.is_truncated
      assert row.payload_size == 900
    end

    test "but not one PostgreSQL cannot hold as text, nor a binary frame", %{
      ctx: ctx,
      db_id: db_id
    } do
      :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, "a\0b")
      assert %{payload_text: nil, payload_binary: "a\0b"} = await_stored(db_id)
    end

    test "a binary frame of control characters stays binary", %{ctx: ctx, db_id: db_id} do
      :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :binary, <<8, 1>>)
      assert %{payload_text: nil, payload_binary: <<8, 1>>} = await_stored(db_id)
    end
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

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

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

  describe "a Configuration step's body patterns" do
    # The step's patterns ride on the session context, as its directives.
    setup %{ctx: ctx} do
      directives = %{
        redact_request_body: [~s("pin":\\s*"[^"]*")],
        redact_response_body: [~s("iban":\\s*"[^"]*")]
      }

      %{ctx: Map.put(ctx, :redaction, directives)}
    end

    for {direction, kept} <- [
          client_to_server: ~s({"password": "[REDACTED]", "pin": "[REDACTED]", "iban": "SE00"}),
          server_to_client: ~s({"password": "[REDACTED]", "pin": "9876", "iban": "[REDACTED]"})
        ] do
      test "apply to #{direction} messages by side, beside the tenant's", %{
        ctx: ctx,
        db_id: db_id
      } do
        payload = ~s({"password": "hunter2", "pin": "9876", "iban": "SE00"})
        :ok = WebSocketRecorder.record_message(ctx, unquote(direction), :text, payload)

        row = await_stored(db_id)
        assert row.payload_text == unquote(kept)
        assert row.payload_preview == row.payload_text
      end
    end

    test "apply while the tenant's redaction is off", %{ctx: ctx, tenant: tenant, db_id: db_id} do
      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, %{
        tenant
        | redaction_enabled: false
      })

      payload = ~s({"password": "hunter2", "pin": "9876"})
      :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, payload)

      assert await_stored(db_id).payload_text ==
               ~s({"password": "hunter2", "pin": "#{@redacted}"})
    end
  end

  describe "a message longer than what is kept of it" do
    @kept Alternera.Settings.Defaults.body_inline_threshold_bytes()

    test "has a secret the cut splits redacted whole, and keeps its size", %{
      ctx: ctx,
      db_id: db_id
    } do
      # The value starts 5 bytes before the cut and ends past it.
      before = String.duplicate("x", @kept - byte_size(~s("password": "hunte)))
      payload = before <> ~s("password": "hunter2-and-more"} the rest)

      relay(ctx, payload)

      row = await_stored(db_id)
      refute row.payload_text =~ "hunte"
      assert String.starts_with?(row.payload_text, before <> ~s("password": "))
      refute row.payload_text =~ "the rest"
      assert row.is_truncated
      assert row.payload_size == byte_size(payload)
    end

    test "keeps nothing sent after the cut, however much redaction removed", %{
      ctx: ctx,
      db_id: db_id
    } do
      long = ~s("password": "#{String.duplicate("s", @kept - 100)}")
      payload = long <> String.duplicate("y", @kept) <> ~s("password": "hunter2-and-more"})

      relay(ctx, payload)

      row = await_stored(db_id)
      assert row.payload_text =~ ~r/\A"password": "\[REDACTED\]"y+\z/
      assert byte_size(row.payload_text) < 200
      assert row.is_truncated
      assert row.payload_size == byte_size(payload)
    end

    test "is kept to the byte when no pattern matches", %{ctx: ctx, db_id: db_id} do
      payload = String.duplicate("0123456789", div(@kept, 10) + 50)
      relay(ctx, payload)

      row = await_stored(db_id)
      assert row.payload_text == binary_part(payload, 0, @kept)
      assert row.is_truncated
      assert row.payload_size == byte_size(payload)
    end
  end

  # The message as one unmasked frame through the relay's own recorder.
  defp relay(ctx, payload) do
    frame = <<0x81, 127, byte_size(payload)::64>> <> payload

    ctx.session_id
    |> WebSocketFrameRecorder.new(:server_to_client, session_ctx: ctx)
    |> WebSocketFrameRecorder.feed(frame)
    |> WebSocketFrameRecorder.close()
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
          payload_binary: m.payload_binary,
          payload_preview: m.payload_preview,
          payload_size: m.payload_size,
          is_truncated: m.is_truncated,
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
