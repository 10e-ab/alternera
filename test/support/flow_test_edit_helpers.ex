defmodule AlterneraWeb.FlowTestEditHelpers do
  @moduledoc """
  The setup and helpers of the tests of a test on the flow
  (`AlterneraWeb.PipelinesLive.FlowTestEditTest`,
  `AlterneraWeb.PipelinesLive.FlowTestEditSidebarTest` and
  `AlterneraWeb.PipelinesLive.FlowTestEditDraftsTest`). The tests live in
  three files so that ExUnit runs them side by side: each test builds a
  pipeline, a recorded exchange and a saved test and mounts the whole flow
  page, and one module's tests run one after another.
  """

  use AlterneraWeb, :verified_routes

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  @endpoint AlterneraWeb.Endpoint

  @p "#pipeline-flow-pte"
  def setup_flow_test_edit(%{conn: conn}) do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    proxy_user =
      create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          before: [
            %{
              "id" => "lookup",
              "plugin" => "request",
              "settings" => %{
                "method" => "GET",
                "url" => "https://stock.example/check",
                "proxy_user_id" => proxy_user.id,
                "target" => %{"in" => "vars", "name" => "stock"}
              }
            }
          ],
          implementation: [%{"id" => "up", "type" => "upstream"}]
        }
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        direction: :reverse,
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"100000001D"}),
        response_body_size: 23
      })

    call =
      ListFixtures.create_http_exchange(tenant, %{
        method: "GET",
        url: "https://stock.example/check",
        parent_exchange_id: exchange.id,
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"stock":3}),
        response_body_size: 11
      })

    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      summary: %{
        "steps" => [
          %{
            "id" => "lookup",
            "plugin" => "request",
            "summary" => %{"calls" => [%{"exchange_id" => call.id, "attempt" => 1}]}
          }
        ]
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok,
     conn: log_in_user(conn, admin),
     tenant: tenant,
     pipeline: pipeline,
     saved: test,
     admin: admin,
     exchange: exchange}
  end

  def click(view, selector), do: view |> element(selector) |> render_click()

  def open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests")
    render_async(view, 10_000)
    view
  end

  def pick(view, test), do: click(view, "#pipeline-flow-test-#{test.id}-pick")

  def request_methods(view) do
    text =
      view
      |> element("#pipeline-flow-node-request")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    ~r/\bGET\b/ |> Regex.scan(text) |> List.flatten()
  end

  def edit(view, test) do
    pick(view, test)
    click(view, "#pipeline-flow-test-edit")
    view
  end

  # The flow's hook pushes it, for a click that did not end a drag.
  def node_at(view, path), do: render_hook(view, "select_node", %{"path" => path})

  def facts(view, path) do
    view |> element("[id='pipeline-flow-facts-#{path}']") |> render()
  end

  def fact_texts(view, path) do
    view
    |> facts(path)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".alternera-flow-fact")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  def stored(ctx, test) do
    Ash.get!(PipelineTest, test.id, authorize?: false, tenant: ctx.tenant.id, load: [:stubs])
  end

  def upstream(ctx, test) do
    ctx |> stored(test) |> Map.fetch!(:stubs) |> Enum.find(&(&1.kind == :upstream))
  end

  def rename(view, name, form \\ "#{@p}-heading-form"),
    do: view |> form(form, %{"name" => name}) |> render_change()

  def step_assertions(ctx, test) do
    Compare.step_assertions(stored(ctx, test).expectations)
  end

  def response_body(ctx, view, id) do
    click(view, "#{@p}-save")

    stored(ctx, ctx.saved).expectations
    |> Compare.all_assertions()
    |> Enum.find(&(&1["id"] == id))
  end

  def called_draft(view) do
    html = render(view)

    Regex.scan(~r/pipeline-flow-pte-assertion-([0-9a-f-]{36})-remove/, html)
    |> Enum.map(fn [_whole, id] -> %{"id" => id} end)
  end
end
