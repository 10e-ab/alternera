defmodule Alternera.Mcp.UnmaskedViewerTest do
  @moduledoc """
  The MCP traffic tools mask for every caller except one who may see the
  recorded values (`Alternera.MaskingAccess`): a tenant-admin key of a
  tenant admin. Such a caller reads headers, query params, URLs and bodies as
  they are stored, and a search of theirs matches the stored values.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Mcp.ObservabilityTools
  alias Alternera.Mcp.ProxyTools

  @secret "sup3r-s3cret-value"
  @bearer "Bearer abc123"
  @body "grant_type=client_credentials&client_secret=#{@secret}"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: ["client_secret=[^&\\s]*"],
        allow_filter_on_masked_data: false
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange =
      Alternera.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://idp.example.com/token?token=#{@secret}",
        status_code: 200,
        request_headers: %{"authorization" => @bearer},
        query_params: %{"token" => @secret},
        response_headers: %{},
        request_storage_type: :inline_text,
        request_text_body: @body,
        request_body_size: byte_size(@body),
        request_content_type: "application/x-www-form-urlencoded",
        response_time_us: 1000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    viewer = create_user(%{})
    viewer_membership = create_membership(viewer, tenant, "log_viewer")

    {:ok,
     tenant: tenant,
     exchange: exchange,
     admin: admin,
     viewer: viewer,
     viewer_membership: viewer_membership}
  end

  defp run(module, action, args, actor, tenant) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  describe "search_http_proxy_logs" do
    test "returns the stored values to a tenant-admin key", ctx do
      actor = with_api_key(ctx.admin, :tenant_admin)

      assert {:ok, %{logs: [log]}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 %{hours: 1, detail: true},
                 actor,
                 ctx.tenant
               )

      assert log.headers["authorization"] == @bearer
      assert log.query_params["token"] == @secret
      assert log.url =~ @secret
      assert log.request_body =~ @secret
    end

    test "masks for a lower key of the same tenant admin", ctx do
      actor = with_api_key(ctx.admin, :log_viewer)

      assert {:ok, %{logs: [log]}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 %{hours: 1, detail: true},
                 actor,
                 ctx.tenant
               )

      refute log.headers["authorization"] == @bearer
      refute log.query_params["token"] == @secret
      refute log.url =~ @secret
      refute log.request_body =~ @secret
    end

    test "masks for a log viewer", ctx do
      actor = with_api_key(ctx.viewer, :log_viewer)

      assert {:ok, %{logs: [log]}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 %{hours: 1, detail: true},
                 actor,
                 ctx.tenant
               )

      refute log.headers["authorization"] == @bearer
      refute log.request_body =~ @secret
    end

    test "a masked value is found only by a caller who may see it", ctx do
      args = %{hours: 1, body_contains: @secret}

      assert {:ok, %{logs: [_]}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 args,
                 with_api_key(ctx.admin, :tenant_admin),
                 ctx.tenant
               )

      assert {:ok, %{logs: []}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 args,
                 with_api_key(ctx.viewer, :log_viewer),
                 ctx.tenant
               )
    end
  end

  describe "get_http_exchange_body" do
    test "returns the stored body to a tenant-admin key, masked to others", ctx do
      args = %{exchange_id: ctx.exchange.id, body_type: "request"}

      assert {:ok, %{content: @body}} =
               run(
                 ProxyTools,
                 :get_http_exchange_body,
                 args,
                 with_api_key(ctx.admin, :tenant_admin),
                 ctx.tenant
               )

      assert {:ok, %{content: masked}} =
               run(
                 ProxyTools,
                 :get_http_exchange_body,
                 args,
                 with_api_key(ctx.viewer, :log_viewer),
                 ctx.tenant
               )

      refute masked =~ @secret
    end
  end

  describe "search_websocket_messages" do
    setup ctx do
      session =
        Alternera.ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://ws.example.com/feed?token=#{@secret}"
        })

      Alternera.ListFixtures.create_ws_message(ctx.tenant, session, %{payload_text: @body})

      :ok
    end

    test "preview and session URL are stored values for a tenant-admin key only", ctx do
      admin = with_api_key(ctx.admin, :tenant_admin)
      viewer = with_api_key(ctx.viewer, :log_viewer)

      assert {:ok, %{messages: [message]}} =
               run(ObservabilityTools, :search_websocket_messages, %{hours: 1}, admin, ctx.tenant)

      assert message.payload_preview == @body

      assert {:ok, %{messages: [message]}} =
               run(
                 ObservabilityTools,
                 :search_websocket_messages,
                 %{hours: 1},
                 viewer,
                 ctx.tenant
               )

      refute message.payload_preview =~ @secret

      assert {:ok, %{sessions: [session]}} =
               run(ObservabilityTools, :search_websocket_sessions, %{hours: 1}, admin, ctx.tenant)

      assert session.upstream_url =~ @secret

      assert {:ok, %{sessions: [session]}} =
               run(
                 ObservabilityTools,
                 :search_websocket_sessions,
                 %{hours: 1},
                 viewer,
                 ctx.tenant
               )

      refute session.upstream_url =~ @secret
    end
  end

  describe "the view_unmasked flag (:masking_access)" do
    setup ctx do
      Alternera.Licensing.put_test_override(:features, %{masking_access: true})

      ctx.viewer_membership
      |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
        actor: Alternera.SystemActor.new()
      )
      |> Ash.update!()

      :ok
    end

    # MCP tools require an API-key actor (`Alternera.Checks.ApiKeyRole`
    # matches only a key), so the key itself must ALSO carry the flag — a
    # plain key does not inherit its owner's membership flag (see
    # `Alternera.MaskingAccessTest`'s two-sided rule directly).
    defp flagged_key(user), do: with_api_key(user, :log_viewer) |> put_view_unmasked(true)

    defp put_view_unmasked(actor, value) do
      put_in(actor.__metadata__[:api_key][:view_unmasked], value)
    end

    test "a log_viewer with the flag reads unmasked via search_http_proxy_logs", ctx do
      actor = flagged_key(ctx.viewer)

      assert {:ok, %{logs: [log]}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 %{hours: 1, detail: true},
                 actor,
                 ctx.tenant
               )

      assert log.headers["authorization"] == @bearer
      assert log.request_body =~ @secret
    end

    test "ignored while :masking_access is off, even though the flag is stored", ctx do
      Alternera.Licensing.put_test_override(:features, %{masking_access: false})
      actor = flagged_key(ctx.viewer)

      assert {:ok, %{logs: [log]}} =
               run(
                 ProxyTools,
                 :search_http_proxy_logs,
                 %{hours: 1, detail: true},
                 actor,
                 ctx.tenant
               )

      refute log.headers["authorization"] == @bearer
    end
  end
end
