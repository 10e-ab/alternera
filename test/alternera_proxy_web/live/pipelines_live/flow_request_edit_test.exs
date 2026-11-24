defmodule AlterneraProxyWeb.PipelinesLive.FlowRequestEditTest do
  @moduledoc """
  The request of the flow's Preview edited on the Request end
  (`FlowRequestForm`), on the page and in the Workbench tab: the dry run
  takes it, the Inputs button and the Request end say so, Back to recorded
  undoes it, and a masked value's raw form never reaches the viewer.

  async: false — the LiveView process reads the application-wide settings
  cache, which holds the tenant's masking.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxyWeb.PipelinesLive.FlowRequest
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  @secret "s3cr3t-value"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["x-secret"],
        mask_query_params: ["token"],
        mask_body_patterns: [~S("password"\s*:\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    host = "edit-#{tenant.id}.example.com"

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Edit #{System.unique_integer([:positive])}",
          host_pattern: host,
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://#{host}/a",
        method: "GET",
        request_headers: %{"x-secret" => @secret, "accept" => "text/plain"},
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"}
      })

    {:ok, tenant: tenant, pipeline: pipeline, exchange: exchange}
  end

  defp open(conn, user, pipeline, exchange) do
    {:ok, view, _html} =
      live(log_in_user(conn, user), ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    render_hook(view, "select_node", %{"path" => "request"})
    view
  end

  defp change(view, request) do
    view |> form("#pipeline-flow-request-form", request: request) |> render_change()
    render_async(view)
  end

  defp row_index(view, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("input[value='#{name}']")
    |> LazyHTML.attribute("id")
    |> hd()
    |> then(&Regex.run(~r/header-(\d+)-name/, &1, capture: :all_but_first))
    |> hd()
  end

  test "the URL edited: the dry run runs on it, and the bar and the Request end say so",
       %{conn: conn, tenant: tenant} = ctx do
    view = open(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, ctx.exchange)

    assert has_element?(view, "#pipeline-flow-node-match-result", "matched")
    refute has_element?(view, "#pipeline-flow-inputs-edited")
    refute has_element?(view, "#pipeline-flow-request-edited")
    refute has_element?(view, "#pipeline-flow-request-reset")

    change(view, %{url: "https://elsewhere.example.com/a"})

    assert has_element?(view, "#pipeline-flow-node-match-result", "not matched")

    assert has_element?(
             view,
             "#pipeline-flow-inputs-button #pipeline-flow-inputs-edited",
             "edited"
           )

    assert has_element?(
             view,
             "#pipeline-flow-node-request #pipeline-flow-request-edited",
             "edited"
           )

    view |> element("#pipeline-flow-request-reset") |> render_click()
    render_async(view)

    refute has_element?(view, "#pipeline-flow-node-match-result", "not matched")
    refute has_element?(view, "#pipeline-flow-inputs-edited")
    refute has_element?(view, "#pipeline-flow-request-edited")
    refute has_element?(view, "#pipeline-flow-request-reset")
  end

  test "the method edited reaches the dry run", %{conn: conn, tenant: tenant} = ctx do
    view = open(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, ctx.exchange)

    change(view, %{method: "DELETE"})

    assert has_element?(view, "#pipeline-flow-inputs-edited")
    assert has_element?(view, "#pipeline-flow-request-method option[selected]", "DELETE")
    assert has_element?(view, "#pipeline-flow-node-request", "DELETE")

    state = :sys.get_state(view.pid).socket.assigns.flow
    assert {:ok, result} = state.preview.dry
    assert result.request.before.method == "DELETE"
  end

  test "a URL that is not one is said so and keeps the recorded one",
       %{conn: conn, tenant: tenant} = ctx do
    view = open(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, ctx.exchange)

    change(view, %{url: "/just/a/path"})

    assert has_element?(
             view,
             "#pipeline-flow-request-url-note",
             "Not a full URL: the recorded URL runs."
           )

    refute has_element?(view, "#pipeline-flow-inputs-edited")
    refute has_element?(view, "#pipeline-flow-node-match-result", "not matched")
  end

  test "Inputs selects the Request end, whatever is selected",
       %{conn: conn, tenant: tenant} = ctx do
    view = open(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, ctx.exchange)

    render_hook(view, "select_node", %{"path" => "implementation/0"})
    refute has_element?(view, "#pipeline-flow-request-form")

    view |> element("#pipeline-flow-inputs-button") |> render_click()

    assert has_element?(view, "#pipeline-flow-request-form")
    assert has_element?(view, "#pipeline-flow[data-flow-selected='request']")
  end

  test "a header row added and removed", %{conn: conn, tenant: tenant} = ctx do
    view = open(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, ctx.exchange)

    assert has_element?(view, "#pipeline-flow-request-header-1")
    refute has_element?(view, "#pipeline-flow-request-header-2")

    view |> element("#pipeline-flow-request-header-add") |> render_click()
    render_async(view)
    assert has_element?(view, "#pipeline-flow-request-header-2")
    refute has_element?(view, "#pipeline-flow-inputs-edited")

    view |> element("#pipeline-flow-request-header-2-remove") |> render_click()
    render_async(view)
    refute has_element?(view, "#pipeline-flow-request-header-2")

    view |> element("#pipeline-flow-request-header-0-remove") |> render_click()
    render_async(view)
    assert has_element?(view, "#pipeline-flow-inputs-edited")
  end

  describe "a viewer who is not shown masked values" do
    setup %{tenant: tenant} do
      {:ok, viewer: MaskingFixtures.member(tenant, "log_viewer")}
    end

    test "the form never holds the raw header", %{conn: conn, viewer: viewer} = ctx do
      view = open(conn, viewer, ctx.pipeline, ctx.exchange)

      assert has_element?(view, "#pipeline-flow-request-form")
      assert has_element?(view, "input[value='x-secret']")
      refute render(view) =~ @secret
    end

    test "editing beside a masked header keeps the raw value in the run",
         %{conn: conn, viewer: viewer} = ctx do
      view = open(conn, viewer, ctx.pipeline, ctx.exchange)
      at = row_index(view, "accept")

      change(view, %{headers: %{at => %{value: "text/html"}}})

      assert has_element?(view, "#pipeline-flow-inputs-edited")
      refute render(view) =~ @secret

      flow = :sys.get_state(view.pid).socket.assigns.flow

      headers =
        FlowRequest.values(
          flow.preview.request_base,
          flow.preview.edit.request
        ).headers

      assert headers["x-secret"] == @secret
      assert headers["accept"] == "text/html"
    end
  end

  describe "a viewer who may see masked values" do
    setup %{tenant: tenant} do
      {:ok, admin: MaskingFixtures.member(tenant, "tenant_admin")}
    end

    test "sees the masked header as the token, reveals it with the eye and hides it again",
         %{conn: conn, admin: admin} = ctx do
      view = open(conn, admin, ctx.pipeline, ctx.exchange)
      at = row_index(view, "x-secret")
      value = "#pipeline-flow-request-header-#{at}-value"

      refute render(view) =~ @secret
      assert has_element?(view, "#{value}-masked")

      view |> element("#{value}-reveal") |> render_click()
      assert has_element?(view, "#{value}[value='#{@secret}']")

      view |> element("#{value}-hide") |> render_click()
      refute render(view) =~ @secret
      refute has_element?(view, "#pipeline-flow-inputs-edited")
    end

    test "a revealed value left as recorded is no change; one typed over runs",
         %{conn: conn, admin: admin} = ctx do
      view = open(conn, admin, ctx.pipeline, ctx.exchange)
      at = row_index(view, "x-secret")
      view |> element("#pipeline-flow-request-header-#{at}-value-reveal") |> render_click()

      change(view, %{headers: %{at => %{value: @secret}}})
      refute has_element?(view, "#pipeline-flow-inputs-edited")

      change(view, %{headers: %{at => %{value: "typed"}}})
      flow = :sys.get_state(view.pid).socket.assigns.flow
      headers = FlowRequest.values(flow.preview.request_base, flow.preview.edit.request).headers
      assert headers["x-secret"] == "typed"
    end
  end

  test "Connect on the Request end connects the previewed exchange on Configuration",
       %{conn: conn, tenant: tenant} = ctx do
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    view = open(conn, admin, ctx.pipeline, ctx.exchange)

    # Configuration: no Executions list is read, and Connect still works.
    assert is_nil(:sys.get_state(view.pid).socket.assigns.flow.executions)
    view |> element("#pipeline-flow-preview-connect") |> render_click()

    flow = :sys.get_state(view.pid).socket.assigns.flow
    assert FlowState.linked_exchange_id(flow) == ctx.exchange.id
    refute has_element?(view, "#pipeline-flow-preview-connect")
  end

  describe "a viewer who may see masked values, in the rest of the flow" do
    setup %{tenant: tenant} do
      {:ok, admin: MaskingFixtures.member(tenant, "tenant_admin")}
    end

    test "sees the URL's masked query parameter and the body's masked text as the mask",
         %{conn: conn, admin: admin, tenant: tenant} = ctx do
      body = ~s({"password":"pw-secret","qty":1})

      exchange =
        create_http_exchange(tenant, %{
          url: "https://edit-#{tenant.id}.example.com/a?page=2&token=tok-secret",
          method: "POST",
          request_headers: %{"content-type" => "application/json"},
          request_storage_type: :inline_text,
          request_text_body: body,
          request_body_size: byte_size(body),
          status_code: 200,
          response_headers: %{"content-type" => "text/plain"}
        })

      view = open(conn, admin, ctx.pipeline, exchange)
      page = render(view)

      refute page =~ "tok-secret"
      refute page =~ "pw-secret"
      assert has_element?(view, "#pipeline-flow-request-url[value*='page=2']")
      assert has_element?(view, "#pipeline-flow-request-url[value*='token=']")
      assert has_element?(view, "#pipeline-flow-request-body", "qty")
      assert has_element?(view, "#pipeline-flow-request-body-find[data-mode='textarea']")
      assert has_element?(view, "#pipeline-flow-request-body-find-mirror")
      assert has_element?(view, "#pipeline-flow-request-body", "password")

      render_hook(view, "select_node", %{"path" => "response"})
      render_async(view)
      page = render(view)
      refute page =~ "tok-secret"
      refute page =~ "pw-secret"
    end

    test "sees a saved test's masked header as the mask",
         %{conn: conn, admin: admin, tenant: tenant} = ctx do
      exchange =
        create_http_exchange(tenant, %{
          url: "https://edit-#{tenant.id}.example.com/a",
          method: "GET",
          direction: :reverse,
          request_headers: %{"x-secret" => @secret, "accept" => "text/plain"},
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [ctx.pipeline.id],
          response_headers: %{"content-type" => "text/plain"}
        })

      {:ok, test} =
        PipelineTests.save_from_exchange(
          exchange.id,
          ctx.pipeline.id,
          admin,
          tenant.id
        )

      {:ok, view, _html} =
        live(log_in_user(conn, admin), ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=tests")

      render_async(view, 10_000)
      view |> element("#pipeline-flow-test-#{test.id}-pick") |> render_click()
      render_async(view, 10_000)

      # What the canvas draws of the picked test (`FlowTestFacts`) comes
      # from its read-only view: masked by the tenant's lists.
      draft = :sys.get_state(view.pid).socket.assigns.flow.tests.viewing.draft
      assert inspect(draft) =~ "x-secret"
      refute inspect(draft) =~ @secret
      refute render(view) =~ @secret
    end
  end

  describe "a viewer who is not shown masked values, overriding one" do
    setup %{tenant: tenant} do
      {:ok, viewer: MaskingFixtures.member(tenant, "log_viewer")}
    end

    test "gets a pencil, not an eye; an empty override keeps the recorded value",
         %{conn: conn, viewer: viewer} = ctx do
      view = open(conn, viewer, ctx.pipeline, ctx.exchange)
      at = row_index(view, "x-secret")
      value = "#pipeline-flow-request-header-#{at}-value"

      refute has_element?(view, "#{value}-reveal")
      view |> element("#{value}-override") |> render_click()
      assert has_element?(view, "#{value}[value='']")
      refute has_element?(view, "#pipeline-flow-inputs-edited")

      flow = :sys.get_state(view.pid).socket.assigns.flow
      headers = FlowRequest.values(flow.preview.request_base, flow.preview.edit.request)
      assert headers == %{}

      view |> element("#{value}-discard") |> render_click()
      assert has_element?(view, "#{value}-masked")
      refute render(view) =~ @secret
    end
  end

  test "the Workbench tab edits and selects too", %{conn: conn, pipeline: pipeline} = ctx do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)
    item = "pipeline-flow:#{pipeline.id}?exchange=#{ctx.exchange.id}"
    user = MaskingFixtures.member(ctx.tenant, "tenant_admin")

    {:ok, view, _html} = live_isolated(log_in_user(conn, user), WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
    render_hook(view, "open", %{"item" => item})
    render_async(view)

    canvas = Workbench.item_dom_id("pipeline-flow:#{pipeline.id}") <> "-flow"

    view |> element("##{canvas}-inputs-button") |> render_click()
    assert has_element?(view, "##{canvas}-request-form")

    view
    |> form("##{canvas}-request-form", request: %{url: "https://elsewhere.example.com/a"})
    |> render_change()

    render_async(view)

    assert has_element?(view, "##{canvas}-inputs-edited")
    assert has_element?(view, "##{canvas}-node-match-result", "not matched")
  end
end
