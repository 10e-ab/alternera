defmodule AlterneraWeb.PipelinesLive.FlowTestEditTest do
  @moduledoc """
  A test on the flow (`FlowTestFacts`, `FlowTestEditing`, `FlowTestSidebar`):
  the normal diagram carries the picked test's facts at its nodes' bottoms;
  the footer's Edit enters test edit mode, where a click on a node shows
  that node's part of the test in the details column, through the
  Workbench's test editor (`PipelineTestEditor`); the bar saves, discards
  and runs the test; unsaved changes ask before they go; a read-only member
  sees it all disabled; the Workbench's flow tab hosts it too; and nothing
  there touches the pipeline.

  Each test's editing session is keyed by its own pipeline, and it carries
  its opener's `$callers` (sandbox connection, gate override, settings-cache
  instance), so the application's supervisor and registry are shared
  without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.ExportImport.Exporter
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Review
  alias AlterneraWeb.Workbench

  @p "#pipeline-flow-pte"
  @bar "#pipeline-flow-test-bar"
  @sidebar "#pipeline-flow-test-editor"
  @step_path "implementation/0"
  @call_path "before/0"

  setup %{conn: conn} do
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

  defp click(view, selector), do: view |> element(selector) |> render_click()

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests")
    render_async(view, 10_000)
    view
  end

  defp pick(view, test), do: click(view, "#pipeline-flow-test-#{test.id}-pick")

  defp request_methods(view) do
    text =
      view
      |> element("#pipeline-flow-node-request")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    ~r/\bGET\b/ |> Regex.scan(text) |> List.flatten()
  end

  defp edit(view, test) do
    pick(view, test)
    click(view, "#pipeline-flow-test-edit")
    view
  end

  # The flow's hook pushes it, for a click that did not end a drag.
  defp node_at(view, path), do: render_hook(view, "select_node", %{"path" => path})

  defp facts(view, path) do
    view |> element("[id='pipeline-flow-facts-#{path}']") |> render()
  end

  defp fact_texts(view, path) do
    view
    |> facts(path)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".alternera-flow-fact")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp stored(ctx, test) do
    Ash.get!(PipelineTest, test.id, authorize?: false, tenant: ctx.tenant.id, load: [:stubs])
  end

  defp upstream(ctx, test) do
    ctx |> stored(test) |> Map.fetch!(:stubs) |> Enum.find(&(&1.kind == :upstream))
  end

  defp rename(view, name, form \\ "#{@p}-heading-form"),
    do: view |> form(form, %{"name" => name}) |> render_change()

  defp step_assertions(ctx, test) do
    Compare.step_assertions(stored(ctx, test).expectations)
  end

  describe "the facts" do
    test "each node shows the test's, the normal diagram around them", ctx do
      view = open_tests(ctx.conn, ctx.pipeline)
      pick(view, ctx.saved)

      assert has_element?(view, "[id='pipeline-flow-node-#{@step_path}']")
      assert has_element?(view, "#pipeline-flow-test-method", "GET")
      assert facts(view, @step_path) =~ "Mocked 200"
      refute has_element?(view, "#{@bar}")

      render_async(view, 10_000)
      assert has_element?(view, "#pipeline-flow-test-outcome", "Passed")
      # The test's own assertions sit under the Response end, outlined.
      assert facts(view, "response") =~ "passed"
      assert has_element?(view, "#pipeline-flow-node-response.alternera-flow-terminal-tested")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-#{@step_path}'].alternera-flow-node-tested"
             )
    end

    test "the request sent is counted on the Upstream; a switched-off one nowhere", ctx do
      row = fn type, fields ->
        Map.merge(%{"id" => Ecto.UUID.generate(), "type" => type, "enabled" => true}, fields)
      end

      status = row.("status_code", %{"operator" => "equals", "value" => "200"})
      off = row.("status_code", %{"operator" => "equals", "value" => "500", "enabled" => false})
      sent = row.("request_method", %{"operator" => "equals", "value" => "GET"})

      expectations = %{
        "combinator" => "and",
        "enabled" => true,
        "assertions" => [status, off, sent],
        "groups" => [
          %{
            "combinator" => "and",
            "enabled" => false,
            "assertions" => [row.("status_code", %{"operator" => "equals", "value" => "404"})],
            "groups" => []
          }
        ]
      }

      ctx.saved
      |> Ash.Changeset.for_update(:update, %{expectations: expectations})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      view = open_tests(ctx.conn, ctx.pipeline)
      pick(view, ctx.saved)

      # One on each, the switched-off two not counted, not even as waiting.
      assert fact_texts(view, "response") == ["1 assertion passed"]
      assert fact_texts(view, @step_path) == ["Mocked 200", "1 assertion passed"]
    end

    test "Request shows one method, the test's, over a previewed exchange", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}")

      assert request_methods(view) == ["GET"]

      click(view, "#pipeline-flow-mode-tests")
      render_async(view, 10_000)
      pick(view, ctx.saved)
      click(view, "#pipeline-flow-mode [phx-value-tab='configuration']")

      # The exchange is previewed again: its method is what would double.
      assert has_element?(view, "#pipeline-flow-request-facts")
      assert has_element?(view, "#pipeline-flow-test-method", "GET")
      assert request_methods(view) == ["GET"]
    end

    test "a Called assertion says what it counted, and a miss says so", ctx do
      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      node_at(view, @call_path)
      click(view, "#{@p}-step-add-called")
      assert facts(view, @call_path) =~ "Spy: 1 assertion"

      click(view, "#{@p}-run")
      render_async(view, 10_000)
      assert facts(view, @call_path) =~ "Spy: 1 passed"
      assert has_element?(view, "[id='pipeline-flow-facts-#{@call_path}'] [data-tone='pass']")

      [%{"id" => id}] =
        view |> called_draft()

      view
      |> form("#{@p}-step-form", %{"assertions" => %{id => %{"value" => "2"}}})
      |> render_change()

      click(view, "#{@p}-run")
      render_async(view, 10_000)
      assert facts(view, @call_path) =~ "Spy: 1 failed"
      assert has_element?(view, "[id='pipeline-flow-facts-#{@call_path}'] [data-tone='fail']")

      assert has_element?(
               view,
               "[id^='pipeline-flow-pte-assertion-'][id$='-reason']",
               "called 1 time"
             )
    end
  end

  test "the footer's Edit enters edit mode, keeps the node, and Done goes back", ctx do
    view = open_tests(ctx.conn, ctx.pipeline)

    # One test is always picked.
    assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-pick[aria-pressed='true']")
    refute has_element?(view, "#pipeline-flow-edit")
    refute has_element?(view, "#pipeline-flow-test-panel-close")
    refute has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-edit")
    assert has_element?(view, "#{@sidebar}[data-test-view]")

    node_at(view, @call_path)
    assert has_element?(view, "#{@p}-step-fields[disabled]")
    click(view, "#pipeline-flow-test-edit")

    assert has_element?(view, "#{@bar}-name", ctx.saved.name)
    refute has_element?(view, "#pipeline-flow-test-edit")
    refute has_element?(view, "#{@sidebar}[data-test-view]")
    assert has_element?(view, "#{@p}-step-add-called")

    click(view, "#{@bar}-done")
    refute has_element?(view, @bar)
    assert has_element?(view, "#{@sidebar}[data-test-view]")
    assert has_element?(view, "#{@p}-step-fields[disabled]")
  end

  describe "without editing, the sidebar shows it all, read-only" do
    setup ctx, do: {:ok, view: open_tests(ctx.conn, ctx.pipeline)}

    test "no node: the test, Store seed, Ignore, Last run and History", %{view: view} = ctx do
      render_async(view, 10_000)
      assert has_element?(view, "h3#{@p}-name")
      assert has_element?(view, "#{@sidebar} [data-tab-item][phx-value-tab='ignore']")
      assert has_element?(view, "#pipeline-flow-test-panel-result", "Passed")
      assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-history-toggle")
      refute has_element?(view, "#{@p}-section-close")
    end

    test "each node, disabled, with nothing to add", %{view: view} do
      node_at(view, "request")
      assert has_element?(view, "#{@p}-section-title", "Request")
      assert has_element?(view, "#{@p}-request-form")

      node_at(view, @step_path)
      assert has_element?(view, "#{@p}-section-title", "Upstream")
      assert has_element?(view, "#{@p}-step-fields[disabled]")
      refute has_element?(view, "#{@p}-step-add-called")

      node_at(view, "response")
      assert has_element?(view, "#{@p}-section-title", "Response")
      refute has_element?(view, "#pipeline-flow-node-details")
    end

    test "Response shows each expectation's result", %{view: view} do
      render_async(view, 10_000)
      node_at(view, "response")
      assert has_element?(view, "[id^='pipeline-flow-pte-assertion-'][id$='-result']", "Passed")
    end

    test "an end picked goes when another tab is shown", %{view: view} do
      node_at(view, "response")
      click(view, "#pipeline-flow-mode button[phx-value-tab='configuration']")
      refute has_element?(view, @sidebar)
    end
  end

  test "picking the picked row keeps it; deleting it picks the next", ctx do
    {:ok, other} =
      PipelineTests.save_from_exchange(ctx.exchange.id, ctx.pipeline.id, ctx.admin, ctx.tenant.id)

    view = open_tests(ctx.conn, ctx.pipeline)
    pick(view, ctx.saved)
    assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-pick[aria-pressed='true']")
    pick(view, ctx.saved)
    assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-pick[aria-pressed='true']")

    click(view, "#pipeline-flow-test-#{ctx.saved.id}-delete")
    assert has_element?(view, "#pipeline-flow-test-#{other.id}-pick[aria-pressed='true']")
  end

  test "a read-only member has no Edit, and sees the test", ctx do
    member = MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = ctx.conn |> log_in_user(member) |> open_tests(ctx.pipeline)

    refute has_element?(view, "#pipeline-flow-test-edit")
    assert has_element?(view, "#{@sidebar}[data-test-view]")
    assert has_element?(view, "h3#{@p}-name")
  end

  test "suggestions add what the run recorded, and a new row is filled", ctx do
    view = ctx.conn |> open_tests(ctx.pipeline)
    render_async(view, 10_000)
    click(view, "#pipeline-flow-test-edit")
    node_at(view, @call_path)

    assert has_element?(view, "#{@p}-suggestions [data-source='run']", "Called exactly 1")
    view |> element("#{@p}-suggestions button", "Called exactly 1") |> render_click()
    refute has_element?(view, "#{@p}-suggestions", "Called exactly 1")

    refute has_element?(view, "#{@p}-step-add-step_outcome")
    click(view, "#{@p}-step-add-step_output")
    click(view, "#{@p}-save")

    assert [
             %{"type" => "step_called", "value" => 1},
             %{"type" => "step_output", "value" => value}
           ] = step_assertions(ctx, ctx.saved)

    assert value != ""
    assert PipelineTests.run(stored(ctx, ctx.saved), ctx.tenant.id).outcome == :passed
  end

  describe "the sidebar, by node" do
    setup ctx do
      {:ok, view: ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)}
    end

    test "with no node: name, labels, Enabled, Store seed and Ignore", %{view: view} do
      assert has_element?(view, "#{@p}-name:not([disabled])")
      assert has_element?(view, "#{@sidebar} [data-tab-item][phx-value-tab='seed']")
      click(view, "#{@sidebar} [data-tab-item][phx-value-tab='ignore']")
      refute has_element?(view, "#{@p}-section-close")
    end

    test "the Request node: its request, saved on the test", ctx do
      node_at(ctx.view, "request")
      assert has_element?(ctx.view, "#{@p}-section-title", "Request")

      ctx.view
      |> form("#{@p}-request-form", %{"input" => %{"url" => "http://parts.example/parts/2"}})
      |> render_change()

      assert has_element?(ctx.view, "#{@p}-dirty")
      click(ctx.view, "#{@p}-save")

      refute has_element?(ctx.view, "#{@p}-dirty")
      assert has_element?(ctx.view, @bar)
      assert stored(ctx, ctx.saved).input["url"] == "http://parts.example/parts/2"

      click(ctx.view, "#{@p}-section-close")
      assert has_element?(ctx.view, "#{@p}-section-title", "Test")
    end

    test "the Upstream: its mock and the request sent", ctx do
      upstream = upstream(ctx, ctx.saved)
      node_at(ctx.view, @step_path)

      ctx.view
      |> form("#{@p}-answers-form", %{"stubs" => %{upstream.id => %{"status_code" => "201"}}})
      |> render_change()

      click(ctx.view, "#{@p}-step-add-request_url")
      assert has_element?(ctx.view, "#{@p}-step-assertions [id$='-value']")
      assert facts(ctx.view, @step_path) =~ "Mocked 201"

      click(ctx.view, "#{@p}-save")
      assert upstream(ctx, ctx.saved).status_code == 201
    end

    test "a Request step: its mock, by step, in order", ctx do
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-answer")
      click(ctx.view, "#{@p}-save")

      calls = stored(ctx, ctx.saved).stubs |> Enum.filter(&(&1.kind == :call))

      assert [%{step_id: "lookup", ordinal: 0}, %{step_id: "lookup", ordinal: 1}] =
               Enum.sort_by(calls, & &1.ordinal)

      assert facts(ctx.view, @call_path) =~ "Mocked"
    end

    test "any step: a Called and an outcome assertion, stored with the test", ctx do
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-called")
      click(ctx.view, "#{@p}-step-add-step_input")
      click(ctx.view, "#{@p}-save")

      pipeline_id = to_string(ctx.pipeline.id)

      assert [
               %{"type" => "step_called", "step_id" => "lookup", "pipeline_id" => ^pipeline_id},
               %{"type" => "step_input", "step_id" => "lookup"}
             ] = step_assertions(ctx, ctx.saved)

      # Gone again.
      [%{"id" => id} | _rest] = step_assertions(ctx, ctx.saved)
      click(ctx.view, "#pipeline-flow-pte-assertion-#{id}-remove")
      click(ctx.view, "#{@p}-save")
      assert [%{"type" => "step_input"}] = step_assertions(ctx, ctx.saved)
    end

    test "a spy's whole body takes a test's body inputs, a JSON body a path", ctx do
      render_async(ctx.view, 10_000)
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-step_output")

      [%{"id" => id}] = called_draft(ctx.view)
      row = "#pipeline-flow-pte-assertion-#{id}"

      target = fn target ->
        ctx.view
        |> form("#{@p}-step-form", %{"assertions" => %{id => %{"target" => target}}})
        |> render_change()
      end

      target.("response:body")
      ignore = "#{row} [id$='-ignore-fields']"
      assert has_element?(ctx.view, ignore)
      refute has_element?(ctx.view, "#{row}-path")

      ctx.view |> element(ignore) |> render_blur(%{"value" => "$.t"})
      click(ctx.view, "#{@p}-save")
      assert [%{"ignore_fields" => "$.t"}] = step_assertions(ctx, ctx.saved)

      ctx.view
      |> form("#{@p}-step-form", %{"assertions" => %{id => %{"operator" => "json_schema"}}})
      |> render_change()

      # The JSON body has no schema check, so the row starts over.
      target.("response:json")
      assert has_element?(ctx.view, "#{row}-path")
      refute has_element?(ctx.view, ignore)
      click(ctx.view, "#{@p}-save")
      assert [%{"part" => "json", "operator" => "equals"}] = step_assertions(ctx, ctx.saved)
    end

    test "a pass here clears a stored failure, and Review failures with it", ctx do
      review = "#pipeline-flow-tests-review"
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-step_output")
      [%{"id" => id}] = called_draft(ctx.view)

      set_value = fn value ->
        ctx.view
        |> form("#{@p}-step-form", %{"assertions" => %{id => %{"value" => value}}})
        |> render_change()
      end

      recorded = fn ->
        [%{"value" => value}] = step_assertions(ctx, ctx.saved)
        value
      end

      click(ctx.view, "#{@p}-save")
      passing = recorded.()
      set_value.("something else")
      click(ctx.view, "#{@p}-save")
      click(ctx.view, "#{@bar}-done")

      click(ctx.view, "#pipeline-flow-tests-run-saved")
      render_async(ctx.view, 10_000)
      assert has_element?(ctx.view, review)

      click(ctx.view, "#pipeline-flow-test-edit")
      node_at(ctx.view, @call_path)
      set_value.(passing)
      click(ctx.view, "#{@p}-save")
      click(ctx.view, "#{@p}-run")
      render_async(ctx.view, 10_000)

      refute has_element?(ctx.view, review)
      refute render(ctx.view) =~ "Last stored run"
    end

    test "opening the pipeline says what fails, before Tests is shown", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      refute has_element?(view, "#pipeline-flow-mode-tests-failing")

      failing = %{
        "id" => Ecto.UUID.generate(),
        "type" => "status_code",
        "enabled" => true,
        "operator" => "equals",
        "value" => "599"
      }

      ctx.saved
      |> Ash.Changeset.for_update(:update, %{
        expectations: Map.update!(ctx.saved.expectations, "assertions", &(&1 ++ [failing]))
      })
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, _run, [%{outcome: :failed}]} =
        PipelineTests.run_after_save(to_string(ctx.pipeline.id), ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      assert has_element?(view, "#pipeline-flow-mode-tests-failing", "1 failing")
      assert has_element?(view, "#pipeline-flow-mode-tests[aria-checked='false']")
    end

    test "the review's Ignore writes the spy row's own list", ctx do
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-step_output")
      click(ctx.view, "#{@p}-save")
      [%{"id" => id}] = step_assertions(ctx, ctx.saved)

      assert {:ok, _test} =
               Review.ignore_pipeline_field(
                 stored(ctx, ctx.saved),
                 {:spy_body, id, "$.t"},
                 :test,
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )

      assert [%{"ignore_fields" => "$.t", "normalize_json" => true}] =
               step_assertions(ctx, ctx.saved)
    end

    test "a failing spy shows its diff, and Accept takes what was recorded", ctx do
      render_async(ctx.view, 10_000)
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-step_output")

      [%{"id" => id}] = called_draft(ctx.view)
      row = "#pipeline-flow-pte-assertion-#{id}"

      ctx.view
      |> form("#{@p}-step-form", %{"assertions" => %{id => %{"value" => "something else"}}})
      |> render_change()

      click(ctx.view, "#{@p}-run")
      render_async(ctx.view, 10_000)
      assert has_element?(ctx.view, "#{row}-diff")

      click(ctx.view, "#{row}-accept")
      refute has_element?(ctx.view, "#{row}-diff")

      click(ctx.view, "#{@p}-run")
      render_async(ctx.view, 10_000)
      assert has_element?(ctx.view, "#{row}-result", "Passed")
    end

    test "a spy's Output shows what was recorded, passes, and fails on another value", ctx do
      render_async(ctx.view, 10_000)
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-step_output")

      [%{"id" => id}] = called_draft(ctx.view)
      row = "#pipeline-flow-pte-assertion-#{id}"
      assert has_element?(ctx.view, "#{row}-recorded")

      click(ctx.view, "#{@p}-run")
      render_async(ctx.view, 10_000)
      assert has_element?(ctx.view, "#{row}-result", "Passed")
      assert facts(ctx.view, @call_path) =~ "Spy: 1 passed"

      ctx.view
      |> form("#{@p}-step-form", %{"assertions" => %{id => %{"value" => "something else"}}})
      |> render_change()

      click(ctx.view, "#{@p}-run")
      render_async(ctx.view, 10_000)
      assert has_element?(ctx.view, "#{row}-result", "Failed")
      assert has_element?(ctx.view, "#{row}-reason", "did not equal")
      assert facts(ctx.view, @call_path) =~ "Spy: 1 failed"

      # The Response's list of all the test's assertions names it too.
      node_at(ctx.view, "response")
      assert render(ctx.view) =~ "Step lookup: request url"
    end

    test "a saved Outcome still shows, with its delete; none can be added", ctx do
      outcome = %{
        "id" => Ecto.UUID.generate(),
        "type" => "step_outcome",
        "enabled" => true,
        "pipeline_id" => to_string(ctx.pipeline.id),
        "step_id" => "lookup",
        "operator" => "equals",
        "value" => "applied"
      }

      expectations = Map.update!(ctx.saved.expectations, "assertions", &(&1 ++ [outcome]))

      ctx.saved
      |> Ash.Changeset.for_update(:update, %{expectations: expectations})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      node_at(view, @call_path)
      refute has_element?(view, "#{@p}-step-add-step_outcome")
      assert has_element?(view, "#pipeline-flow-pte-assertion-#{outcome["id"]}-remove")
    end

    test "a failing Response row shows its diff; Ignore and Accept settle it", ctx do
      id = Ecto.UUID.generate()

      body = %{
        "id" => id,
        "type" => "response_body",
        "enabled" => true,
        "operator" => "equals",
        "value" => ~s({"partNo":"another"})
      }

      expectations = Map.update!(ctx.saved.expectations, "assertions", &(&1 ++ [body]))

      ctx.saved
      |> Ash.Changeset.for_update(:update, %{expectations: expectations})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      click(view, "#{@p}-run")
      render_async(view, 10_000)
      node_at(view, "response")

      diff = "#{@sidebar} [id$='-diff']"
      assert has_element?(view, diff, "partNo")
      click(view, "#{@sidebar} [id$='-ignore-0']")
      click(view, "#{@sidebar} [id$='-accept']")
      refute has_element?(view, diff)

      assert %{"ignore_fields" => "$.partNo", "value" => value} = response_body(ctx, view, id)
      assert value =~ "100000001D"
    end

    test "the Response node: the whole-test expectations", ctx do
      node_at(ctx.view, "response")
      assert has_element?(ctx.view, "#{@p}-section-title", "Response")
      assert render(ctx.view) =~ "Status code"
    end

    test "Discard goes back to what was read; Save waits for a change", ctx do
      assert has_element?(ctx.view, "#{@p}-save[disabled]")
      node_at(ctx.view, @call_path)
      click(ctx.view, "#{@p}-step-add-called")
      assert has_element?(ctx.view, "#{@p}-dirty")
      refute has_element?(ctx.view, "#{@p}-save[disabled]")

      click(ctx.view, "#{@p}-discard")

      refute has_element?(ctx.view, "#{@p}-dirty")
      assert has_element?(ctx.view, "#{@p}-save[disabled]")
      refute has_element?(ctx.view, "[id^='pipeline-flow-pte-assertion-']")
      assert step_assertions(ctx, ctx.saved) == []
    end
  end

  test "a run result taken keeps the step's assertions, and the run passes", ctx do
    upstream = upstream(ctx, ctx.saved)
    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)

    node_at(view, @call_path)
    click(view, "#{@p}-step-add-called")
    node_at(view, @step_path)

    view
    |> form("#{@p}-answers-form", %{"stubs" => %{upstream.id => %{"status_code" => "201"}}})
    |> render_change()

    click(view, "#{@p}-run")
    render_async(view, 10_000)
    assert has_element?(view, "#pipeline-flow-test-outcome", "Failed")

    click(view, "#{@p}-take")
    click(view, "#{@p}-save")

    assert has_element?(view, "#pipeline-flow-tests-notice", "Saved test")
    render_async(view, 10_000)

    saved = stored(ctx, ctx.saved)
    assert [%{"type" => "step_called"}] = Compare.step_assertions(saved.expectations)
    assert PipelineTests.run(saved, ctx.tenant.id).outcome == :passed
  end

  test "a stored run reports a step's assertion, and an export carries it", ctx do
    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
    node_at(view, @call_path)
    click(view, "#{@p}-step-add-called")
    click(view, "#{@p}-save")
    render_async(view, 10_000)
    click(view, "#{@bar}-done")

    click(view, "#pipeline-flow-tests-run-saved")
    render_async(view, 10_000)

    assert [%{outcome: :passed}] = PipelineTests.history(ctx.saved, ctx.tenant.id)
    [stored] = Ash.read!(PipelineTestResult, authorize?: false, tenant: ctx.tenant.id)
    assert inspect(stored.assertion_results) =~ "step_called"

    [exported] =
      Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      |> Exporter.export_pipeline()
      |> Map.fetch!("tests")

    assert [%{"type" => "step_called"}] = Compare.step_assertions(exported["expectations"])
  end

  test "an existing test keeps loading, and saving it changes no expectations", ctx do
    before = stored(ctx, ctx.saved)
    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)

    rename(view, "Renamed")
    click(view, "#{@p}-save")

    now = stored(ctx, ctx.saved)
    assert now.name == "Renamed"
    assert now.expectations == before.expectations
    assert PipelineTests.run(now, ctx.tenant.id).outcome == :passed
  end

  describe "with unsaved changes" do
    setup ctx do
      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      rename(view, "Changed")
      {:ok, view: view}
    end

    test "Done asks; Keep editing keeps the draft, Discard and close ends", %{view: view} do
      click(view, "#{@bar}-done")
      assert has_element?(view, "#{@bar}-warning", "unsaved changes")

      click(view, "#{@bar}-stay")
      refute has_element?(view, "#{@bar}-warning")
      assert has_element?(view, "#{@p}-name[value='Changed']")

      click(view, "#{@bar}-done")
      click(view, "#{@bar}-discard")
      refute has_element?(view, @bar)
    end

    test "a node picked keeps the draft, without asking", %{view: view} do
      node_at(view, "request")
      refute has_element?(view, "#{@bar}-warning")
      assert has_element?(view, "#{@p}-dirty")
    end

    test "the guard's hook is on while they last", %{view: view} do
      assert has_element?(view, "#{@bar}-unsaved[phx-hook='UnsavedGuard']")
      click(view, "#{@p}-discard")
      refute has_element?(view, "#{@bar}-unsaved")
    end

    test "another tab asks, and goes there on Discard", %{view: view} do
      click(view, "#pipeline-flow-mode button[phx-value-tab='history']")
      assert has_element?(view, "#{@bar}-warning")
      assert has_element?(view, "#pipeline-flow-tests-panel")

      click(view, "#{@bar}-discard")
      refute has_element?(view, @bar)
      refute has_element?(view, "#pipeline-flow-tests-panel")
    end

    test "Text edits the test, as YAML, and the diagram comes back", ctx do
      %{view: view} = ctx

      render_hook(view, "flow_layout", %{"layout" => "text"})
      assert has_element?(view, "#pipeline-flow[data-layout=text]")
      assert has_element?(view, "[id$=pipeline-test-text-source]")
      refute has_element?(view, "#pipeline-flow-parallel")

      text = view |> element("[id$=pipeline-test-text-source]") |> render()
      assert text =~ "expectations:"

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: Renamed in text\n"})

      assert has_element?(view, "#pipeline-flow-test-bar-name", "Renamed in text")
      assert has_element?(view, "[id$=pipeline-test-text-source]")

      render_hook(view, "flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, "#pipeline-flow[data-layout=canvas]")
      assert has_element?(view, "#pipeline-flow-test-bar-name", "Renamed in text")
      refute has_element?(view, "#{@bar}-warning")
    end

    test "text that cannot be read changes nothing", ctx do
      %{view: view} = ctx
      render_hook(view, "flow_layout", %{"layout" => "text"})
      name = view |> element("#pipeline-flow-test-bar-name") |> render()

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: [\n"})

      assert_push_event(view, "pipeline_test_text:diagnostics", %{diagnostics: [_ | _]})
      assert view |> element("#pipeline-flow-test-bar-name") |> render() == name
      assert has_element?(view, "[id$=pipeline-test-text-unreadable][phx-hook=UnsavedGuard]")

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: Readable\n"})

      refute has_element?(view, "[id$=pipeline-test-text-unreadable]")
    end

    test "Parallel edits the test, in columns", %{view: view} do
      render_hook(view, "flow_layout", %{"layout" => "parallel"})
      assert has_element?(view, "#pipeline-flow[data-test-editing=true]")
      assert has_element?(view, "#pipeline-flow[data-layout=parallel]")
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "picking another test asks, and opens it on Discard", ctx do
      {:ok, other} =
        PipelineTests.save_from_exchange(
          ctx.exchange.id,
          ctx.pipeline.id,
          ctx.admin,
          ctx.tenant.id
        )

      view = ctx.view
      click(view, "#pipeline-flow-tests-run")
      pick(view, other)
      assert has_element?(view, "#{@bar}-warning")

      click(view, "#{@bar}-discard")
      assert has_element?(view, @bar)
      assert has_element?(view, "#{@p}-name[value='#{other.name}']")
    end
  end

  describe "a test changed elsewhere, with unsaved changes" do
    setup ctx do
      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      rename(view, "Mine")

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      click(view, "#{@p}-save")
      {:ok, view: view}
    end

    test "the save is refused, and the editor says why", %{view: view} = ctx do
      assert has_element?(view, "#{@p}-changed-elsewhere")
      assert has_element?(view, "#{@p}-name[value='Mine']")
      assert stored(ctx, ctx.saved).name == "Theirs"
    end

    test "Read it again takes the saved test", %{view: view} = ctx do
      click(view, "#{@p}-read-stored")

      refute has_element?(view, "#{@p}-changed-elsewhere")
      assert has_element?(view, "#{@p}-name[value='Theirs']")
      refute has_element?(view, "#{@p}-dirty")
      assert stored(ctx, ctx.saved).name == "Theirs"
    end

    test "Keep my changes saves them over it", %{view: view} = ctx do
      click(view, "#{@p}-keep-mine")

      refute has_element?(view, "#{@p}-changed-elsewhere")
      assert has_element?(view, "#{@p}-name[value='Mine']")
      click(view, "#{@p}-save")

      assert stored(ctx, ctx.saved).name == "Mine"
    end
  end

  test "New test opens it; saved, it joins the list", ctx do
    view = open_tests(ctx.conn, ctx.pipeline)
    click(view, "#pipeline-flow-tests-new")

    assert has_element?(view, "#{@bar}-name", "New test")
    rename(view, "By hand")
    click(view, "#{@p}-save")
    assert has_element?(view, "#{@p}-error", "take its result as expectations")

    node_at(view, "request")

    view
    |> form("#{@p}-request-form", %{"input" => %{"url" => "http://parts.example/parts/1"}})
    |> render_change()

    click(view, "#{@p}-run")
    render_async(view, 10_000)
    click(view, "#{@p}-take")
    click(view, "#{@p}-save")

    assert has_element?(view, "#{@bar}-name", "By hand")

    {:ok, tests} =
      PipelineTest.list_for_pipeline(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)

    new = Enum.find(tests, &(&1.name == "By hand"))
    assert has_element?(view, "#pipeline-flow-test-#{new.id}")
  end

  test "New test opens it on a pipeline with no tests yet", ctx do
    Ash.destroy!(stored(ctx, ctx.saved), authorize?: false, tenant: ctx.tenant.id)

    view = open_tests(ctx.conn, ctx.pipeline)
    assert has_element?(view, "#pipeline-flow-tests-none")

    click(view, "#pipeline-flow-tests-new")

    assert has_element?(view, "#{@bar}-name", "New test")
  end

  test "the pipeline and its draft are left alone", ctx do
    before = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    key = Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id)

    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)

    node_at(view, @call_path)
    click(view, "#{@p}-step-add-called")
    click(view, "#{@p}-run")
    render_async(view, 10_000)
    click(view, "#{@p}-save")
    render_async(view, 10_000)

    assert [_called] = step_assertions(ctx, ctx.saved)
    assert Sessions.lookup(key) == nil

    now = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)

    assert Map.take(now, [:updated_at, :revision, :implementation]) ==
             Map.take(before, [:updated_at, :revision, :implementation])

    click(view, "#{@bar}-done")
    assert has_element?(view, "#pipeline-flow-test-edit")
  end

  test "Parallel: the footer's Edit goes to the canvas", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
    render_hook(view, "flow_layout", %{"layout" => "parallel"})
    click(view, "#pipeline-flow-mode-tests")
    render_async(view, 10_000)

    click(view, "#pipeline-flow-test-edit")

    assert has_element?(view, @bar)
    refute has_element?(view, "#pipeline-editor-form")
    assert has_element?(view, "[id='pipeline-flow-node-#{@step_path}']")
  end

  describe "in the Workbench's flow tab" do
    setup ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/pipelines?pipeline_tab=tests",
        "stored" => nil
      })

      key = "pipeline-flow:#{ctx.pipeline.id}"
      render_hook(view, "open", %{"item" => key})
      render_async(view, 10_000)

      id = "#" <> Workbench.item_dom_id(key) <> "-flow"
      click(view, "#{id}-test-edit")

      {:ok,
       view: view, id: id, pte: "#p0-" <> Workbench.item_dom_id(key) <> "-flow-pte", key: key}
    end

    test "a step's assertion is added and saved on the test",
         %{view: view, id: id, pte: pte} = ctx do
      assert has_element?(view, "#{id}-test-bar")
      view |> element(id) |> render_hook("select_node", %{"path" => @call_path})
      click(view, "#{pte}-step-add-called")
      click(view, "#{pte}-save")

      assert [%{"type" => "step_called"}] = step_assertions(ctx, ctx.saved)
      assert has_element?(view, "#{id}-tests-notice", "Saved test")
    end

    # A review's verdict (Accept, Ignore) writes the test while the flow's
    # editor has it open; a save from the old copy would be stale.
    test "the review closing reads the open test again", %{view: view, pte: pte} = ctx do
      render_hook(view, "open_test_review", %{
        "pipeline" => to_string(ctx.pipeline.id),
        "tenant" => to_string(ctx.tenant.id),
        "mode" => "failures"
      })

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Fixed by the review"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      send(view.pid, {:pipeline_test_review_closed})
      assert has_element?(view, "#{pte}-name[value='Fixed by the review']")

      rename(view, "Mine", "#{pte}-heading-form")
      click(view, "#{pte}-save")

      refute has_element?(view, "#{pte}-error")
      assert stored(ctx, ctx.saved).name == "Mine"
    end

    test "the review closing over unsaved changes keeps them and says so",
         %{view: view, pte: pte} = ctx do
      rename(view, "Mine", "#{pte}-heading-form")

      render_hook(view, "open_test_review", %{
        "pipeline" => to_string(ctx.pipeline.id),
        "tenant" => to_string(ctx.tenant.id),
        "mode" => "failures"
      })

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Fixed by the review"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      send(view.pid, {:pipeline_test_review_closed})

      assert has_element?(view, "#{pte}-changed-elsewhere")
      assert has_element?(view, "#{pte}-name[value='Mine']")
    end

    test "closing the tab asks; Discard and close closes it", %{
      view: view,
      id: id,
      pte: pte,
      key: key
    } do
      rename(view, "From the tab", "#{pte}-heading-form")

      view |> render_hook("close", %{"key" => key})
      assert has_element?(view, "#{id}-test-bar-warning")

      click(view, "#{id}-test-bar-discard")
      refute has_element?(view, id)
    end
  end

  describe "the Workbench's test editor" do
    test "a review closed over its pipeline reads the test again", ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-test:#{ctx.saved.id}"})
      render_async(view, 10_000)

      render_hook(view, "open_test_review", %{
        "pipeline" => to_string(ctx.pipeline.id),
        "tenant" => to_string(ctx.tenant.id),
        "mode" => "failures"
      })

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Fixed by the review"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      send(view.pid, {:pipeline_test_review_closed})
      assert has_element?(view, "#p0-pte-name[value='Fixed by the review']")

      rename(view, "Kept", "#p0-pte-heading-form")
      click(view, "#p0-pte-save")
      assert stored(ctx, ctx.saved).name == "Kept"
    end

    test "shows a step's assertions and keeps them on save", ctx do
      expectations = stored(ctx, ctx.saved).expectations

      called = %{
        "id" => Ecto.UUID.generate(),
        "type" => "step_called",
        "enabled" => true,
        "pipeline_id" => to_string(ctx.pipeline.id),
        "step_id" => "lookup",
        "operator" => "never",
        "value" => 0
      }

      {:ok, _test} =
        stored(ctx, ctx.saved)
        |> Ash.Changeset.for_update(:update, %{
          expectations: Map.update!(expectations, "assertions", &(&1 ++ [called]))
        })
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      key = "pipeline-test:#{ctx.saved.id}"
      render_hook(view, "open", %{"item" => key})
      render_async(view, 10_000)

      click(view, "#p0-pte-tabs [data-tab-item][phx-value-tab='expectations']")
      assert render(view) =~ "Called"
      assert render(view) =~ "Step lookup"

      rename(view, "Kept", "#p0-pte-heading-form")
      click(view, "#p0-pte-save")

      assert stored(ctx, ctx.saved).name == "Kept"
      assert [%{"type" => "step_called", "operator" => "never"}] = step_assertions(ctx, ctx.saved)
    end
  end

  defp response_body(ctx, view, id) do
    click(view, "#{@p}-save")

    stored(ctx, ctx.saved).expectations
    |> Compare.all_assertions()
    |> Enum.find(&(&1["id"] == id))
  end

  defp called_draft(view) do
    html = render(view)

    Regex.scan(~r/pipeline-flow-pte-assertion-([0-9a-f-]{36})-remove/, html)
    |> Enum.map(fn [_whole, id] -> %{"id" => id} end)
  end
end
