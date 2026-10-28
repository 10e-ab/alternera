defmodule AlterneraProxy.Mcp.ObservabilityToolsRecordingGapTest do
  @moduledoc """
  WebSocket recording-gap fields on the query surfaces.

  `websocket_sessions.recording_stopped_reason` records why per-frame
  recording stopped for a session (e.g. `pmd_inflate_error:client_to_server`,
  `malformed_frame`); `messages_recording_skipped` counts oversized messages
  the recorder dropped. Both mark a recording gap. Forwarding is a verbatim
  relay and is unaffected by a gap, so a gap is invisible unless a surface
  exposes it — before this, both were reachable only by raw SQL: neither the
  MCP `search_websocket_sessions` tool nor the JSON:API index returned or
  filtered on either.

  Pins: the MCP `recording_stopped` / `recording_stopped_reason` /
  `recording_skipped_min` filters, both fields in the MCP result rows, and
  both fields in the JSON:API `default_fields`.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Mcp.ObservabilityTools
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()

    clean = create_session!(tenant, nil)
    inflate_c2s = create_session!(tenant, "pmd_inflate_error:client_to_server")
    inflate_s2c = create_session!(tenant, "pmd_inflate_error:server_to_client")
    malformed = create_session!(tenant, "malformed_frame", skipped: 4)
    oversized = create_session!(tenant, nil, skipped: 2)

    {:ok,
     tenant: tenant,
     clean: clean,
     inflate_c2s: inflate_c2s,
     inflate_s2c: inflate_s2c,
     malformed: malformed,
     oversized: oversized}
  end

  describe "search_websocket_sessions recording gap filters" do
    test "recording_stopped: true returns only sessions whose recorder stopped", %{
      tenant: tenant,
      inflate_c2s: inflate_c2s,
      inflate_s2c: inflate_s2c,
      malformed: malformed
    } do
      assert {:ok, %{sessions: sessions, count: 3}} =
               run(:search_websocket_sessions, %{hours: 1, recording_stopped: true}, tenant)

      assert ids(sessions) == MapSet.new([inflate_c2s.id, inflate_s2c.id, malformed.id])
      assert Enum.all?(sessions, &(&1.recording_stopped_reason != nil))
    end

    # The tool description promises exactly this: `false` means the recorder ran
    # to the end, NOT that the recording is complete — a session that skipped
    # oversized frames still has a gap and still comes back here.
    test "recording_stopped: false returns only sessions whose recorder ran to the end", %{
      tenant: tenant,
      clean: clean,
      oversized: oversized
    } do
      assert {:ok, %{sessions: sessions, count: 2}} =
               run(:search_websocket_sessions, %{hours: 1, recording_stopped: false}, tenant)

      assert ids(sessions) == MapSet.new([clean.id, oversized.id])
      assert Enum.all?(sessions, &(&1.recording_stopped_reason == nil))

      by_id = Map.new(sessions, &{&1.id, &1})
      assert by_id[oversized.id].messages_recording_skipped == 2
    end

    test "recording_stopped_reason matches the reason prefix across directions", %{
      tenant: tenant,
      inflate_c2s: inflate_c2s,
      inflate_s2c: inflate_s2c
    } do
      assert {:ok, %{sessions: sessions, count: 2}} =
               run(
                 :search_websocket_sessions,
                 %{hours: 1, recording_stopped_reason: "pmd_inflate_error"},
                 tenant
               )

      assert ids(sessions) == MapSet.new([inflate_c2s.id, inflate_s2c.id])
    end

    test "recording_stopped_reason supports | for OR", %{
      tenant: tenant,
      inflate_c2s: inflate_c2s,
      malformed: malformed
    } do
      assert {:ok, %{sessions: sessions, count: 2}} =
               run(
                 :search_websocket_sessions,
                 %{
                   hours: 1,
                   recording_stopped_reason: "pmd_inflate_error:client_to_server|malformed_frame"
                 },
                 tenant
               )

      assert ids(sessions) == MapSet.new([inflate_c2s.id, malformed.id])
    end

    test "unfiltered results carry the reason so a gap is never invisible", %{
      tenant: tenant,
      clean: clean,
      malformed: malformed
    } do
      assert {:ok, %{sessions: sessions, count: 5}} =
               run(:search_websocket_sessions, %{hours: 1}, tenant)

      by_id = Map.new(sessions, &{&1.id, &1})

      assert by_id[malformed.id].recording_stopped_reason == "malformed_frame"
      assert by_id[malformed.id].messages_recording_skipped == 4
      assert by_id[clean.id].recording_stopped_reason == nil
      assert by_id[clean.id].messages_recording_skipped == 0
    end

    test "recording_skipped_min: 1 returns only sessions that skipped a message", %{
      tenant: tenant,
      malformed: malformed,
      oversized: oversized
    } do
      assert {:ok, %{sessions: sessions, count: 2}} =
               run(:search_websocket_sessions, %{hours: 1, recording_skipped_min: 1}, tenant)

      assert ids(sessions) == MapSet.new([malformed.id, oversized.id])
      assert Enum.all?(sessions, &(&1.messages_recording_skipped > 0))
    end

    test "recording_skipped_min thresholds on the skipped count", %{
      tenant: tenant,
      malformed: malformed
    } do
      assert {:ok, %{sessions: [session], count: 1}} =
               run(:search_websocket_sessions, %{hours: 1, recording_skipped_min: 3}, tenant)

      assert session.id == malformed.id
      assert session.messages_recording_skipped == 4
    end
  end

  describe "JSON:API index" do
    setup %{conn: conn, tenant: tenant} do
      admin = TestHelpers.create_user(%{is_super_admin: true, current_tenant_id: tenant.id})

      {:ok, api_key} =
        AlterneraProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: admin.id,
            name: "ws session api test key",
            role: :super_admin,
            expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
        |> put_req_header("content-type", "application/vnd.api+json")

      {:ok, conn: conn}
    end

    test "returns both recording-gap fields in default_fields", %{
      conn: conn,
      tenant: tenant,
      malformed: malformed
    } do
      conn = get(conn, "/api/json/tenants/#{tenant.id}/websocket-sessions")

      assert %{"data" => data} = json_response(conn, 200)

      attrs =
        data
        |> Enum.find(&(&1["id"] == malformed.id))
        |> Map.fetch!("attributes")

      assert attrs["recording_stopped_reason"] == "malformed_frame"
      assert attrs["messages_recording_skipped"] == 4
    end
  end

  # MCP API-key authentication resolves the actor to the real User the key
  # belongs to, with the key in its Ash metadata; ObservabilityTools' policy
  # checks the actor's EFFECTIVE role (the lower of the key's role and the
  # user's current membership role — AlterneraProxy.Accounts.EffectiveRole).
  defp run(action, args, tenant) do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    ObservabilityTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp ids(sessions), do: MapSet.new(sessions, & &1.id)

  # Both gap fields are stamped by the recorder outside the create action
  # (`recording_stopped_reason` via raw SQL in
  # WebSocketRecorder.stop_frame_recording/2), so neither is on an accept
  # list — force them onto the changeset instead.
  defp create_session!(tenant, reason, opts \\ []) do
    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      session_id: "gap-session-#{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://example.com/ws",
      upstream_host: "example.com",
      upstream_port: 443,
      protocol: "wss",
      connected_at: DateTime.utc_now()
    })
    |> Ash.Changeset.force_change_attribute(:recording_stopped_reason, reason)
    |> Ash.Changeset.force_change_attribute(
      :messages_recording_skipped,
      Keyword.get(opts, :skipped, 0)
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
