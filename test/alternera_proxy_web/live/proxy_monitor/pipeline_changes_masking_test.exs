defmodule AlterneraProxyWeb.ProxyMonitor.PipelineChangesMaskingTest do
  @moduledoc """
  The Changes panel (`ExchangeChanges`) is built masked by the tenant's lists
  for every viewer, a viewer who may see masked values included, like the
  panes beside it: the monitor and the search page keep a row only in its
  masked form (the answer is cached with the row), and a permitted viewer
  reveals one value at a time with the panes' peek, which the panel does
  not offer. Checked on the expanded row of the monitor and of the search
  page, in the Pipeline Executions modal of both, and on the Pipelines
  page's Executions tab.
  """

  # async: false — the LiveView processes read the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Components.ExchangeChanges

  @mask AlterneraProxy.Settings.default_mask_value()
  @bearer "Bearer pipeline-set-sekrit"
  @client_token "client-tok-123"
  @forwarded_token "forwarded-tok-456"
  @original "https://maskchanges.example.test/old?token=#{@client_token}"
  @forwarded "https://maskchanges.example.test/new?token=#{@forwarded_token}"

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = MaskingFixtures.member(tenant, "tenant_admin", %{auto_pause_on_expand: false})
    assert MaskingAccess.unmasked?(admin, tenant.id)

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Mask Changes Pipeline",
        host_pattern: "maskchanges.example.test",
        priority: 10
      })

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: @forwarded,
        request_headers: %{"Authorization" => @bearer, "X-Visible" => "shown"},
        query_params: %{"token" => @forwarded_token},
        original_request: %{
          "method" => "GET",
          "url" => @original,
          "headers" => %{"X-Visible" => "shown"}
        },
        applied_pipeline_ids: [pipeline.id]
      })

    execution =
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        method: "GET",
        original_url: @original,
        transformed_url: @forwarded,
        conditions_matched: true,
        summary: %{
          "steps" => [
            %{
              "plugin" => "rewrite",
              "outcome" => "applied",
              "summary" => %{
                "transformations" => [
                  %{"type" => "headers", "set" => %{"Authorization" => @bearer}}
                ]
              }
            }
          ]
        },
        execution_time_us: 900,
        success: true
      })
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    {:ok,
     conn: log_in_user(conn, admin), tenant: tenant, exchange: exchange, execution: execution}
  end

  # The panel at `id` shows the Authorization header the pipeline set and the
  # URL it changed, both masked; no recorded secret reaches the page.
  defp assert_masked_changes(view, id) do
    assert has_element?(view, "##{id}[data-state='ok']")

    headers = view |> element("##{id}-request-headers") |> render()

    assert has_element?(
             view,
             "##{id}-request-headers [data-header='Authorization'][data-status='added']"
           )

    assert headers =~ @mask
    refute headers =~ "pipeline-set-sekrit"

    url = view |> element("##{id}-request-url") |> render()
    assert url =~ "/new"
    assert url =~ "token=#{@mask}"
    refute url =~ @client_token
    refute url =~ @forwarded_token

    panel = view |> element("##{id}") |> render()
    refute panel =~ "pipeline-set-sekrit"
    refute panel =~ @client_token
    refute panel =~ @forwarded_token
  end

  # The viewer is one who may peek: the row's own header pane offers it.
  defp assert_peek_offered(view, exchange) do
    ref = MaskingFixtures.ref("http", exchange, "request_header", "Authorization")
    assert has_element?(view, "[data-peek][phx-value-row='#{ref}']")
  end

  describe "monitor HTTP tab" do
    test "the expanded row's Changes are masked for a viewer who may unmask", ctx do
      ex = ctx.exchange
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)

      view
      |> element("#http-tab [data-row-id='#{ex.id}'] .main-row-content")
      |> render_click()

      assert_peek_offered(view, ex)
      assert_masked_changes(view, "exchange-pipeline-changes-#{ex.id}")
    end

    test "the Pipeline Executions modal's Changes are masked too", ctx do
      ex = ctx.exchange
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)

      view
      |> element("#http-tab [data-row-id='#{ex.id}'] .main-row-content")
      |> render_click()

      view |> element("#show-pipeline-executions-#{ex.id}") |> render_click()
      assert_masked_changes(view, "pipeline-changes")
    end
  end

  describe "search page" do
    test "the expanded row's and the modal's Changes are masked", ctx do
      ex = ctx.exchange

      {:ok, view, _html} =
        live(ctx.conn, "/search?url=maskchanges.example.test&time_range=1440")

      assert_row_rendered(view, ex.id)
      render_click(view, "toggle_expand", %{"id" => ex.id})

      assert_masked_changes(view, "exchange-pipeline-changes-#{ex.id}")

      view |> element("#show-pipeline-executions-#{ex.id}") |> render_click()
      assert_masked_changes(view, "pipeline-changes")
    end
  end

  describe "Executions tab" do
    test "an expanded execution row's Changes are masked", ctx do
      exec = ctx.execution
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_tab=executions&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, exec.id)

      view
      |> element("#pipeline-executions-tab [data-row-id='#{exec.id}'] .main-row-content")
      |> render_click()

      assert_masked_changes(view, "pipeline-changes-#{exec.id}")
    end
  end

  describe "a masked value a pipeline replaced" do
    # The panel goes through the shared masking code the editor's preview
    # uses (`DataMasker.shown_*`); what changed is judged before masking.
    setup %{tenant: tenant} do
      tenant =
        update_tenant_and_sync(tenant, %{
          mask_headers: ["authorization", "client-secret", "x-api-key"],
          mask_body_patterns: [~S("password"\s*:\s*"[^"]*")]
        })

      exchange = %{
        id: "01a10000-0000-7000-8000-0000000000aa",
        tenant_id: tenant.id,
        method: "POST",
        url: "https://maskchanges.example.test/login?token=tok-1",
        request_headers: %{"client-secret" => "pipeline-sekrit-2", "accept" => "*/*"},
        original_request: %{
          "method" => "POST",
          "url" => "https://maskchanges.example.test/login?token=tok-1",
          "headers" => %{"client-secret" => "client-sekrit-1", "accept" => "*/*"}
        },
        request_storage_type: :inline_text,
        request_text_body: ~s({"password": "pw-before", "user": "a"}),
        request_body_size: 38,
        request_content_type: "application/json",
        request_is_truncated: false,
        request_body_decompressed: false,
        status_code: 200,
        response_headers: %{"x-api-key" => "resp-key-2"},
        original_response: %{"headers" => %{"x-api-key" => "resp-key-1"}},
        response_storage_type: nil,
        response_body_size: 0,
        rewritten_bodies: %{
          "request" => %{
            "storage_type" => "inline_text",
            "text" => ~s({"password": "pw-after", "user": "a"}),
            "content_type" => "application/json",
            "size" => 37
          }
        }
      }

      {:ok, tenant: tenant, changes_exchange: exchange}
    end

    defp render_changes(changes) do
      render_component(&ExchangeChanges.changes/1, changes: changes)
    end

    test "reads as the mask token on both sides and as changed", ctx do
      html =
        ctx.changes_exchange
        |> ExchangeChanges.build([], ctx.tenant.id)
        |> render_changes()

      doc = LazyHTML.from_fragment(html)

      for secret <-
            ~w(client-sekrit-1 pipeline-sekrit-2 resp-key-1 resp-key-2 pw-before pw-after tok-1) do
        refute html =~ secret, "#{secret} is shown"
      end

      count = fn selector -> doc |> LazyHTML.query(selector) |> Enum.count() end

      assert count.(
               "#pipeline-changes-request-headers [data-header='client-secret'][data-status='changed']"
             ) == 1

      assert count.(
               "#pipeline-changes-response-headers [data-header='x-api-key'][data-status='changed']"
             ) == 1

      assert count.("#pipeline-changes-request-body[data-changed='true']") == 1
      assert count.("#pipeline-changes-request-body-masked-change") == 1
      assert html =~ @mask
    end

    test "built :unmasked (no panel does), the values show", ctx do
      html =
        ctx.changes_exchange
        |> ExchangeChanges.build([], :unmasked)
        |> render_changes()

      assert html =~ "pipeline-sekrit-2"
      assert html =~ "resp-key-1"
    end
  end

  defp assert_row_rendered(view, id, tries \\ 200) do
    cond do
      has_element?(view, "[data-row-id='#{id}']") -> :ok
      tries == 0 -> flunk("row #{id} never appeared in the view")
      true -> Process.sleep(20) && assert_row_rendered(view, id, tries - 1)
    end
  end
end
