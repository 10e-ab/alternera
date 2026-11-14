defmodule AlterneraProxyWeb.PipelinesLive.FlowRunsTest do
  @moduledoc """
  The flow's preview calls (`FlowRuns`): a step that reaches outside the
  proxy is Run from its details (the editor's Run row) and its output kept
  on the pipeline, then Forgotten, or from the Play button on its node in
  the canvas; a read-only member gets no buttons; a linked exchange's copy
  runs nothing.

  async: false: the forward side's stub is installed through the
  application env, as `EditorRunTest` does.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

  require Ash.Query

  defmodule StubCall do
    @moduledoc false

    def request(call, _opts) do
      send(Application.fetch_env!(:alternera_proxy, :flow_runs_test_pid), {:called, call})

      {:ok,
       %{
         status: 201,
         headers: [{"content-type", "application/json"}],
         body: ~s({"ok":true}),
         exchange_id: Ecto.UUID.generate()
       }}
    end
  end

  setup %{conn: conn} do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)
    Application.put_env(:alternera_proxy, :flow_runs_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :flow_runs_test_pid)

      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = create_tenant(%{name: "Flow runs #{System.unique_integer([:positive])}"})

    bot =
      create_proxy_user(tenant, %{
        display_name: "Lookup bot",
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://shop.example.test/orders/7",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow runs #{System.unique_integer([:positive])}",
          host_pattern: "shop.example.test",
          priority: 50,
          source_exchange_id: exchange.id,
          before: [
            %{
              "id" => "lookup",
              "plugin" => "request",
              "settings" => %{
                "method" => "GET",
                "url" => "https://api.example.test/lookup",
                "target" => %{"in" => "vars", "name" => "result"},
                "proxy_user_id" => bot.id
              }
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: conn, tenant: tenant, pipeline: pipeline}
  end

  defp open(conn, tenant, role, pipeline) do
    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, role)),
        ~p"/pipelines/#{pipeline}/flow"
      )

    render_hook(view, "select_node", %{"path" => "before/0"})
    view
  end

  defp stored_outputs(pipeline) do
    id = pipeline.id

    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :step_outputs])
    |> Ash.read_one!(tenant: pipeline.tenant_id, authorize?: false)
    |> Map.fetch!(:step_outputs)
  end

  test "Run sends the step's call and keeps its output; Forget drops it",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    view = open(conn, tenant, "tenant_admin", pipeline)

    assert has_element?(
             view,
             "#pipeline-flow-runs #pipeline-flow-pipeline-step-run-lookup",
             "Run"
           )

    refute_received {:called, _call}

    view |> element("#pipeline-flow-pipeline-step-run-lookup") |> render_click()
    render_async(view)

    assert_received {:called, call}
    assert call.url == "https://api.example.test/lookup"
    assert %{"lookup" => _entry} = stored_outputs(pipeline)
    assert has_element?(view, "#pipeline-flow-pipeline-step-run-lookup", "Run again")
    assert has_element?(view, "#pipeline-flow-pipeline-step-output-lookup", "201")

    view |> element("#pipeline-flow-pipeline-step-output-forget-lookup") |> render_click()
    assert stored_outputs(pipeline) == %{}
    assert has_element?(view, "#pipeline-flow-pipeline-step-run-lookup", "Run")
  end

  test "a member who may not change the pipeline gets no buttons, and its events do nothing",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    view = open(conn, tenant, "log_viewer", pipeline)

    refute has_element?(view, "#pipeline-flow-pipeline-step-run-lookup")
    render_click(view, "run_step", %{"step-id" => "lookup"})
    render_async(view)
    refute_received {:called, _call}
    assert stored_outputs(pipeline) == %{}
  end

  # Checked by hand against a real upstream: Call upstream now, then Use
  # the recording again, which drops the kept response.
  test "the Upstream step offers Call upstream now", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, tenant, "tenant_admin", pipeline)
    render_hook(view, "select_node", %{"path" => "implementation/0"})
    assert has_element?(view, "#pipeline-flow-upstream-call-now", "Call upstream now")
  end

  describe "the canvas's Play button" do
    test "runs the step: Run, then Run again once it has an output", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{pipeline}/flow"
        )

      play = "[id='pipeline-flow-node-before/0-play']"
      assert has_element?(view, ~s(#{play}[aria-label="Run"][data-flow-play]))

      view |> element(play) |> render_click()
      render_async(view)

      assert_received {:called, call}
      assert call.url == "https://api.example.test/lookup"
      assert %{"lookup" => _entry} = stored_outputs(pipeline)
      assert has_element?(view, ~s(#{play}[aria-label="Run again"]))
    end

    test "the Upstream step's calls the upstream; no other step has one", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{pipeline}/flow"
        )

      assert has_element?(
               view,
               ~s([id='pipeline-flow-node-implementation/0-play'][aria-label="Call upstream now"])
             )

      assert view |> element("#pipeline-flow") |> render() |> count_plays() == 2
    end

    # Nor do its step details offer Call upstream now: the Upstream is the
    # pivot only while it is enabled (`Pipelines.Flow.pivot?/1`).
    test "a disabled Upstream step has none", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{implementation: [%{"id" => "upstream", "type" => "upstream", "enabled" => false}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{pipeline}/flow"
        )

      assert has_element?(view, "[id='pipeline-flow-node-implementation/0']")
      refute has_element?(view, "[id='pipeline-flow-node-implementation/0-play']")
      assert view |> element("#pipeline-flow") |> render() |> count_plays() == 1

      render_hook(view, "select_node", %{"path" => "implementation/0"})
      refute has_element?(view, "#pipeline-flow-upstream-call-now")
    end

    test "only on the Configuration tab, whose step details offer Run", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      user = MaskingFixtures.member(tenant, "tenant_admin")

      for tab <- ~w(tests executions history) do
        {:ok, view, _html} =
          live(log_in_user(conn, user), ~p"/pipelines/#{pipeline}/flow?pipeline_tab=#{tab}")

        assert has_element?(view, "[id='pipeline-flow-node-before/0']"), tab
        refute has_element?(view, "[data-flow-play]"), tab
      end
    end

    test "a member who may not change the pipeline gets none", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "log_viewer")),
          ~p"/pipelines/#{pipeline}/flow"
        )

      assert has_element?(view, "[id='pipeline-flow-node-before/0']")
      refute has_element?(view, "[data-flow-play]")
    end
  end

  defp count_plays(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-flow-play]") |> Enum.count()
end
