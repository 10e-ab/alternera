defmodule AlterneraWeb.PipelinesLive.EditorScriptMemoryLimitTest do
  @moduledoc """
  The Script step's Memory limit in the pipeline editor
  (`Plugins.Script.Editor.advanced/1`): drawn in the step card's Advanced
  section, outside the editor's component, which still takes its events.
  Automatic stores nothing, Flat and Body × store `memory_limit`, a number
  refused shows under it, and Stream mode has no Body ×.
  """
  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.EditorScriptStepHelpers
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  @card "pipeline-step-before-0"

  setup :setup_editor_script_step

  defp pick(view, mode), do: view |> element("##{@card}-memory-mode-#{mode}") |> render_click()

  defp picked?(view, mode),
    do: has_element?(view, "##{@card}-memory-mode-#{mode}[aria-checked='true']")

  defp saved_limit(view, pipeline, tenant) do
    save(view, pipeline)
    [%{"settings" => settings}] = stored_steps(pipeline, tenant)
    settings["memory_limit"]
  end

  test "it is in Advanced, Automatic, and saves nothing", ctx do
    view = open(ctx.conn, ctx.pipeline)

    assert has_element?(view, "##{@card}-advanced-fields ##{@card}-memory")
    refute has_element?(view, "[data-step-editor='script'] ##{@card}-memory")
    assert picked?(view, "automatic")
    assert has_element?(view, "##{@card}-memory-note", "128 MiB for one call")
    assert saved_limit(view, ctx.pipeline, ctx.tenant) == nil
  end

  test "Flat takes a number of MiB, kept beside what is typed in the source", ctx do
    view = open(ctx.conn, ctx.pipeline)
    type_into(view, "#{@card}-source", "return req.body .. '!'")
    pick(view, "flat")
    assert picked?(view, "flat")
    assert has_element?(view, "##{@card}-memory-mib[value='128'][max='512']")

    # The browser sends a plain `phx-change` to the form's target, which
    # the test client does not: the target must be in the push.
    assert has_element?(view, ~s(##{@card}-memory-mib[phx-change*='"target":"#pipeline-step-']))

    type_into(view, "#{@card}-memory-mib", "64")
    assert source(view) =~ "return req.body .. '!'"
    refute has_element?(view, "##{@card}-memory-note", "reserved")
    type_into(view, "#{@card}-memory-mib", "256")
    assert has_element?(view, "##{@card}-memory-note", "reserved before the script runs")

    assert saved_limit(view, ctx.pipeline, ctx.tenant) == %{"mode" => "flat", "mib" => 256}
  end

  test "Body × takes a multiple; Automatic drops the setting", ctx do
    view = open(ctx.conn, ctx.pipeline)
    pick(view, "body")
    type_into(view, "#{@card}-memory-factor", "20")
    assert has_element?(view, "##{@card}-memory-note", "20 × the bodies the script gets")
    assert saved_limit(view, ctx.pipeline, ctx.tenant) == %{"mode" => "body", "factor" => 20}

    pick(view, "automatic")
    assert picked?(view, "automatic")
    assert saved_limit(view, ctx.pipeline, ctx.tenant) == nil
  end

  test "a number over the node's ceiling is refused under the field, as typed and on save",
       ctx do
    view = open(ctx.conn, ctx.pipeline)
    pick(view, "flat")

    capture_log(fn ->
      type_into(view, "#{@card}-memory-mib", "100000")
      assert has_element?(view, "##{@card}-memory-error", "512")
      assert has_element?(view, "##{@card}-memory-mib[aria-invalid='true']")
      refute has_element?(view, "##{@card}-check")

      save(view, ctx.pipeline)
    end)

    assert has_element?(view, "##{@card}-memory-error", "512")
    assert has_element?(view, "##{@card}-advanced-toggle[aria-expanded='true']")
    assert stored_steps(ctx.pipeline, ctx.tenant) == []
  end

  test "Starting heap takes KiB, empty is automatic, and a refusal shows under it", ctx do
    view = open(ctx.conn, ctx.pipeline)
    field = "#{@card}-starting-heap"
    assert has_element?(view, "##{@card}-advanced-fields ##{field}[placeholder='Automatic']")
    assert has_element?(view, ~s(##{field}[phx-change*='"target":"#pipeline-step-']))

    type_into(view, field, "4096")
    assert has_element?(view, "##{@card}-heap-note", "reserved before the script runs")

    pick(view, "flat")
    type_into(view, "#{@card}-memory-mib", "4")
    assert has_element?(view, "##{@card}-heap-note", "Held to 128 KiB")
    save(view, ctx.pipeline)
    [%{"settings" => settings}] = stored_steps(ctx.pipeline, ctx.tenant)
    assert settings["starting_heap_kib"] == 4096

    capture_log(fn ->
      type_into(view, field, "9")
      assert has_element?(view, "##{@card}-heap-error", "Starting heap must be")
      refute has_element?(view, "##{@card}-memory-error")
      save(view, ctx.pipeline)
    end)

    assert has_element?(view, "##{@card}-advanced-toggle[aria-expanded='true']")

    type_into(view, field, "")
    save(view, ctx.pipeline)
    [%{"settings" => settings}] = stored_steps(ctx.pipeline, ctx.tenant)
    refute Map.has_key?(settings, "starting_heap_kib")
  end

  test "switching to Stream drops Body × and turns it off", ctx do
    view = open(ctx.conn, ctx.pipeline)
    pick(view, "body")
    view |> element("##{@card}-mode-stream") |> render_click()

    assert picked?(view, "automatic")
    assert has_element?(view, "##{@card}-memory-mode-body[disabled][title*='Stream mode']")

    pick(view, "flat")
    view |> element("##{@card}-mode-full_body") |> render_click()
    assert picked?(view, "flat")
    assert has_element?(view, "##{@card}-memory-mode-body:not([disabled])")
  end

  test "in the flow view it is under the step's editor, and goes into the draft", ctx do
    step = %{
      "id" => "map",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => "return req.body"}
    }

    Pipeline
    |> Ash.get!(ctx.pipeline.id, tenant: ctx.tenant.id, authorize?: false)
    |> Ash.Changeset.for_update(:update, %{before: [step]}, authorize?: false)
    |> Ash.update!()

    key = Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/0"})

    host = "#pipeline-flow-step-editor"
    view |> element("#{host} [id$='-memory-mode-flat']") |> render_click()
    _ = render(view)
    assert has_element?(view, "#{host} [id$='-memory-mode-flat'][aria-checked='true']")

    %{document: %{"before" => [step]}} = key |> Sessions.lookup() |> Session.snapshot()
    assert step["settings"]["memory_limit"]["mode"] == "flat"
    assert step["settings"]["source"] == "return req.body"
  end
end
