defmodule Alternera.Mcp.MaskedUrlsTest do
  @moduledoc """
  A URL leaving MCP carries its query string, which the screen never shows,
  so the values of the tenant's masked query params must be masked in it —
  `search_http_proxy_logs` returned `url` raw while masking `query_params`
  beside it, and `search_websocket_sessions` returned `upstream_url` raw.
  The sessions tool's `url` filter matched the whole URL too, so it could
  confirm the value it should hide; it now matches the URL with masked
  values blanked while `allow_filter_on_masked_data` is off.
  """
  use AlterneraWeb.ConnCase, async: true

  alias Alternera.DataMasker
  alias Alternera.Mcp.ObservabilityTools
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.ProxyTools
  alias Alternera.Proxy.WebSocketSession
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @mask Alternera.Settings.default_mask_value()
  @secret "tok-5ecret"

  setup do
    tenant =
      TestHelpers.create_tenant(%{
        mask_query_params: ["token"],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp run(module, action, args, tenant) do
    # log_viewer, not tenant_admin: these tools authorize any real tenant
    # role, but a tenant_admin has UNMASKED view of recorded values
    # (Alternera.MaskingAccess) — this file is about the masked-by-
    # default case, so the actor must qualify for the tool without also
    # qualifying to see the raw values.
    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    module
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  describe "DataMasker.mask_url_query/2" do
    test "masks masked params by decoded, case-insensitive name and keeps the rest", %{
      tenant: t
    } do
      assert DataMasker.mask_url_query("https://a.test/p?q=1&Token=#{@secret}#frag", t.id) ==
               "https://a.test/p?q=1&Token=#{@mask}#frag"

      assert DataMasker.mask_url_query("https://a.test/p?tok%65n=#{@secret}&x", t.id) ==
               "https://a.test/p?tok%65n=#{@mask}&x"

      assert DataMasker.mask_url_query("https://a.test/p", t.id) == "https://a.test/p"
    end
  end

  test "search_http_proxy_logs returns the URL with masked param values masked", %{tenant: t} do
    Alternera.ListFixtures.create_http_exchange(t, %{
      url: "https://api.example.test/v1?token=#{@secret}&page=2",
      query_params: %{"token" => @secret, "page" => "2"}
    })

    assert {:ok, %{logs: [log]}} = run(ProxyTools, :search_http_proxy_logs, %{hours: 1}, t)
    assert log.url == "https://api.example.test/v1?token=#{@mask}&page=2"
    refute inspect(log) =~ @secret
  end

  describe "search_websocket_sessions" do
    setup %{tenant: t} do
      session =
        WebSocketSession
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: t.id,
          session_id: "masked-url-#{System.unique_integer([:positive])}",
          client_ip: "127.0.0.1",
          client_port: 12_345,
          upstream_url: "wss://chat.example.test/socket?token=#{@secret}&room=lobby",
          upstream_host: "chat.example.test",
          upstream_port: 443,
          protocol: "wss",
          connected_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: t.id)

      {:ok, session: session}
    end

    test "returns upstream_url with masked param values masked", %{tenant: t} do
      assert {:ok, %{sessions: [s]}} =
               run(ObservabilityTools, :search_websocket_sessions, %{hours: 1}, t)

      assert s.upstream_url == "wss://chat.example.test/socket?token=#{@mask}&room=lobby"
    end

    test "the url filter cannot confirm a masked value", %{tenant: t} do
      assert {:ok, %{sessions: []}} =
               run(ObservabilityTools, :search_websocket_sessions, %{hours: 1, url: @secret}, t)

      assert {:ok, %{sessions: [_]}} =
               run(
                 ObservabilityTools,
                 :search_websocket_sessions,
                 %{hours: 1, url: "room=lobby"},
                 t
               )
    end

    test "the switch restores matching on the stored URL", %{tenant: t} do
      SettingsCache.update_tenant_settings_sync(t.id, %{t | allow_filter_on_masked_data: true})

      assert {:ok, %{sessions: [_]}} =
               run(ObservabilityTools, :search_websocket_sessions, %{hours: 1, url: @secret}, t)
    end
  end

  # The executions' `original_url` is answered masked (`MaskExecutionUrls`);
  # its `url` filter matched the stored URL, query string included, so it
  # confirmed a masked value one guess at a time.
  describe "search_pipeline_executions" do
    setup %{tenant: t} do
      url = "https://api.example.test/cb?token=#{@secret}&page=2"

      Alternera.Pipelines.PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: t.id,
        pipeline_id: Ecto.UUID.generate(),
        exchange_id: Ecto.UUID.generate(),
        method: "GET",
        original_url: url,
        transformed_url: url,
        conditions_matched: true,
        success: true
      })
      |> Ash.create!(authorize?: false, tenant: t.id)

      :ok
    end

    defp executions(t, args) do
      assert {:ok, %{executions: executions}} =
               run(ObservabilityTools, :search_pipeline_executions, Map.put(args, :hours, 1), t)

      executions
    end

    test "the url filter cannot confirm a masked value", %{tenant: t} do
      assert [%{original_url: shown}] = executions(t, %{})
      refute shown =~ @secret

      assert [] = executions(t, %{url: "token=tok-5"})
      assert [] = executions(t, %{url: @secret})
      assert [_] = executions(t, %{url: "page=2"})
    end

    test "the switch restores matching on the stored URL", %{tenant: t} do
      SettingsCache.update_tenant_settings_sync(t.id, %{t | allow_filter_on_masked_data: true})

      assert [_] = executions(t, %{url: @secret})
    end
  end

  # The summary holds what the steps saw. The execution view masks each
  # value as it draws it; the MCP tools handed the stored summary over.
  describe "an execution's summary" do
    @bearer "Bearer hdr-5ecret"

    setup %{tenant: t} do
      headers = %{"authorization" => @bearer, "accept" => "text/plain"}
      set = %{"in" => "request_headers", "name" => "authorization"}

      step = %{
        "name" => "Call",
        "call_request" => %{"url" => "https://a.test/x?token=#{@secret}", "headers" => headers},
        "vars" => %{"authorization" => @bearer, "copied" => @bearer, "plain" => "kept"},
        "summary" => %{"header_vars" => %{"copied" => "authorization"}},
        "outputs" => %{"headers" => headers, "status" => 200},
        "written" => [%{"at" => set, "old" => nil, "new" => @bearer}],
        "error" => %{
          "type" => "http",
          "request" => %{"query" => %{"token" => @secret}},
          "response" => %{"headers" => headers, "body" => "ok"}
        },
        "response" => %{"vars" => %{"authorization" => @bearer}}
      }

      summary = %{
        "steps" => [step, %{"name" => "Run", "calls" => [step]}],
        "called_by" => %{
          "calls" => 1,
          "inputs" => %{"authorization" => @bearer},
          "request" => %{"headers" => headers}
        }
      }

      Alternera.Pipelines.PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: t.id,
        pipeline_id: Ecto.UUID.generate(),
        exchange_id: Ecto.UUID.generate(),
        method: "GET",
        original_url: "https://a.test/x",
        transformed_url: "https://a.test/x",
        conditions_matched: true,
        success: true,
        summary: summary
      })
      |> Ash.create!(authorize?: false, tenant: t.id)

      {:ok, summary: summary}
    end

    test "is masked for a reader who sees the tenant's values masked", %{tenant: t} do
      assert {:ok, %{executions: [%{summary: shown}]}} =
               run(PipelinesTools, :list_pipeline_executions, %{hours: 1}, t)

      refute inspect(shown, limit: :infinity) =~ "5ecret"

      assert [%{"vars" => vars, "written" => [written], "outputs" => outputs}, _run] =
               shown["steps"]

      assert vars == %{"authorization" => @mask, "copied" => @mask, "plain" => "kept"}
      assert %{"old" => nil, "new" => @mask} = written

      assert outputs == %{
               "headers" => %{"authorization" => @mask, "accept" => "text/plain"},
               "status" => 200
             }
    end

    test "is as stored for a tenant admin", %{tenant: t, summary: summary} do
      actor = TestHelpers.member_with_key(t, :tenant_admin)

      assert {:ok, %{executions: [%{summary: ^summary}]}} =
               PipelinesTools
               |> Ash.ActionInput.for_action(:list_pipeline_executions, %{hours: 1},
                 actor: actor,
                 tenant: t.id
               )
               |> Ash.run_action()
    end
  end
end
