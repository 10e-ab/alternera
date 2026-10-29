defmodule AlterneraProxyWeb.PipelinesLive.FlowStepChangesTest do
  @moduledoc """
  What each step changed in the flow's Preview (`FlowStepChanges`,
  `Pipelines.Preview`'s `:trace_steps`, `Runner`'s `trace_steps?`), and
  the whole pipeline's change list on the Response end (`PreviewPanel`),
  masked as the preview is.

  async: false — the LiveView process reads the application-wide settings
  cache, which holds the tenant's masking.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.SettingsCache

  @secret "s3cr3t-value"

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  setup do
    tenant = create_tenant(%{mask_headers: ["x-secret"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Changes #{System.unique_integer([:positive])}",
          host_pattern: "changes-#{tenant.id}.example.com",
          priority: 100,
          before: [
            rewrite("tag", %{"X-Flow" => "tagged"}),
            rewrite("secret", %{"X-Secret" => @secret})
          ],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
          after: [rewrite("out", %{"X-Out" => "done"})]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/a",
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"}
      })

    {:ok, tenant: tenant, pipeline: pipeline, exchange: exchange}
  end

  defp open_preview(conn, user, pipeline, exchange) do
    {:ok, view, _html} =
      live(log_in_user(conn, user), ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    view |> element("#pipeline-flow-mode [phx-value-tab='preview']") |> render_click()
    view
  end

  test "a step's details show what it changed", %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(
        conn,
        MaskingFixtures.member(tenant, "tenant_admin"),
        ctx.pipeline,
        ctx.exchange
      )

    render_hook(view, "select_node", %{"path" => "before/0"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "Request head")
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Flow")
    assert has_element?(view, "#pipeline-flow-preview-changes", "tagged")
    refute has_element?(view, "#pipeline-flow-preview-changes", "X-Secret")

    render_hook(view, "select_node", %{"path" => "after/0"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "Response head")
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Out")
  end

  test "Response shows the whole pipeline's changes", %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(
        conn,
        MaskingFixtures.member(tenant, "tenant_admin"),
        ctx.pipeline,
        ctx.exchange
      )

    render_hook(view, "select_node", %{"path" => "response"})

    assert has_element?(view, "#pipeline-flow-pipeline-changes", "X-Flow")
    assert has_element?(view, "#pipeline-flow-pipeline-changes", "X-Out")

    # Its Refresh runs the dry run again.
    render_hook(view, "run_preview", %{})
    assert has_element?(view, "#pipeline-flow-pipeline-changes", "X-Out")
  end

  test "a masked value a step set stays masked for a viewer",
       %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(conn, MaskingFixtures.member(tenant, "log_viewer"), ctx.pipeline, ctx.exchange)

    render_hook(view, "select_node", %{"path" => "before/1"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Secret")
    refute render(view) =~ @secret
  end

  test "a body step's details show its body before and after",
       %{conn: conn, tenant: tenant} = ctx do
    script = %{
      "id" => "rename",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "mode" => "full_body",
        "source" =>
          ~s|local input = json.decode(res.body)\nreturn json.encode(obj("renamed", input.part))|
      }
    }

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: [script]}, authorize?: false, tenant: tenant.id)
    |> Ash.update!()

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/b",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"part":"P-1"}),
        response_body_size: 12
      })

    view =
      open_preview(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, exchange)

    render_hook(view, "select_node", %{"path" => "after/0"})

    assert has_element?(view, "#pipeline-flow-preview-changes", "Response body")
    assert has_element?(view, "#pipeline-flow-preview-changes", "renamed")
  end

  test "the response's source shows what went to the upstream and what came back",
       %{conn: conn, tenant: tenant} = ctx do
    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/c",
        status_code: 201,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"part":"P-2"}),
        response_body_size: 12
      })

    view =
      open_preview(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, exchange)

    render_hook(view, "select_node", %{"path" => "implementation/0"})

    assert has_element?(view, "#pipeline-flow-preview-upstream-sent", "GET")
    assert has_element?(view, "#pipeline-flow-preview-upstream-sent", "X-Flow")
    assert has_element?(view, "#pipeline-flow-preview-steps", "201")
    assert has_element?(view, "#pipeline-flow-preview-upstream-response", "P-2")
  end

  test "the match shows whether it held and how long matching took",
       %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(
        conn,
        MaskingFixtures.member(tenant, "tenant_admin"),
        ctx.pipeline,
        ctx.exchange
      )

    assert has_element?(view, "#pipeline-flow-node-match-result", "matched")
    assert has_element?(view, "#pipeline-flow-node-match-result", "µs")

    render_hook(view, "select_node", %{"path" => "match"})
    assert has_element?(view, "#pipeline-flow-match-live", "matched")
    assert has_element?(view, "#pipeline-flow-match-time", "µs")
    assert has_element?(view, ~s|#pipeline-flow-match-live-host[data-holds="true"]|)

    render_hook(view, "select_node", %{"path" => "response"})
    assert has_element?(view, "#pipeline-flow-pipeline-changes-pipeline-preview-match-time", "µs")
  end

  describe "Configuration's live preview" do
    test "the canvas shows the outcomes, and a step its result on the exchange",
         %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
        )

      assert has_element?(view, "#pipeline-flow-preview-bar")
      assert has_element?(view, ~s|[data-flow-node="before/0"] .ap-pill|, "applied")
      # Its time beside the outcome.
      assert has_element?(view, ~s|[data-flow-node="before/0"]|, "µs")

      render_hook(view, "select_node", %{"path" => "before/0"})
      assert has_element?(view, "#pipeline-flow-live", "applied")
      # Preview's section for the step: its outcome line with the time.
      assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-steps", "µs")
      assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-changes", "X-Flow")
    end

    test "the step being edited shows what it changed under its box",
         %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
        )

      # Not outside edit mode, even with a step open.
      render_hook(view, "select_node", %{"path" => "before/0"})
      refute has_element?(view, ".ap-flow-node-result")

      view |> element("#pipeline-flow-edit") |> render_click()
      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(view, "[id='pipeline-flow-result-before/0']", "X-Flow: tagged")
      assert has_element?(view, ~s|.ap-flow-node-anchor [data-flow-node="before/0"]|)
      # Only that step's.
      refute has_element?(view, "[id='pipeline-flow-result-after/0']")

      render_hook(view, "select_node", %{"path" => "after/0"})
      assert has_element?(view, "[id='pipeline-flow-result-after/0']", "X-Out: done")
      refute has_element?(view, "[id='pipeline-flow-result-before/0']")
    end

    test "a change in edit mode runs again in the background and the result follows",
         %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
        )

      view |> element("#pipeline-flow-edit") |> render_click()
      render_hook(view, "select_node", %{"path" => "before/0"})

      # The step's header value changed in the draft: the dry run is due
      # again and runs off the page's process.
      render_hook(view, "flow_move_by", %{"path" => "before/0", "step" => "1"})
      render_async(view)

      render_hook(view, "select_node", %{"path" => "before/1"})
      assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-changes", "X-Flow")
      refute has_element?(view, "#pipeline-flow-live-updating")
    end
  end

  test "a preview not asked for the steps' changes carries none", %{tenant: tenant} = ctx do
    _tenant = tenant
    result = ctx.pipeline |> Preview.run(ctx.exchange) |> Preview.mask(:unmasked)

    refute Enum.any?(result.request_outcomes, &Map.has_key?(&1, :changes))
    refute Enum.any?(result.request_outcomes, &Map.has_key?(&1, :trace))
  end
end
