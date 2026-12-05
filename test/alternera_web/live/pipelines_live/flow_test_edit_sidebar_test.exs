defmodule AlterneraWeb.PipelinesLive.FlowTestEditSidebarTest do
  @moduledoc """
  A test on the flow, in test edit mode (`FlowTestSidebar`): a click on a
  node shows that node's part of the test in the details column, through
  the Workbench's test editor (`PipelineTestEditor`), where it is edited,
  diffed against a run, accepted, ignored, saved and discarded.

  Split from `AlterneraWeb.PipelinesLive.FlowTestEditTest` so that ExUnit
  runs the parts side by side; the setup and helpers are
  `AlterneraWeb.FlowTestEditHelpers`. Each test's editing session is keyed
  by its own pipeline and carries its opener's `$callers`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraWeb.FlowTestEditHelpers

  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Review

  @p "#pipeline-flow-pte"
  @bar "#pipeline-flow-test-bar"
  @sidebar "#pipeline-flow-test-editor"
  @step_path "implementation/0"
  @call_path "before/0"

  setup :setup_flow_test_edit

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
end
