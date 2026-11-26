defmodule AlterneraProxyWeb.PipelinesLive.EditorStepIdsTest do
  @moduledoc """
  The editor's Id field on each step (`Pipelines.Step`): a step added
  from the picker has its default step id at once, counted per plugin; a
  stored step shows its own; a cleared field shows the step id save gives
  as its placeholder; an invalid or duplicate step id is flagged as it is
  typed and refused on save under the field; and step ids survive a
  reorder. Ids are unique across the whole tree (every section, every
  depth). Under it, the optional Description field: saved, shown again,
  checked as typed, and shown in the preview's step lists.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo

  @header %{
    "plugin" => "rewrite",
    "settings" => %{
      "direction" => "request",
      "rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]
    }
  }

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Step Ids Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "step_ids_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, steps) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Step Ids #{System.unique_integer([:positive])}",
        host_pattern: "ids.example.com",
        priority: 50
      }
      |> Map.merge(PipelineFactory.sections_from(steps))
      |> PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => plugin}
    })
  end

  defp id_input(view, index),
    do:
      view
      |> element("#pipeline-step-before-#{index}-id")
      |> render()
      |> LazyHTML.from_fragment()

  defp attribute(view, index, attribute) do
    case view |> id_input(index) |> LazyHTML.attribute(attribute) do
      [value] -> value
      [] -> nil
    end
  end

  defp step_key(view, index) do
    [_, key] = Regex.run(~r/^step_id\[(.+)\]$/, attribute(view, index, "name"))
    key
  end

  defp set_id(view, index, step_id) do
    key = step_key(view, index)

    view
    |> element("#pipeline-step-before-#{index}-id")
    |> render_change(%{"_target" => ["step_id", key], "step_id" => %{key => step_id}})
  end

  defp describe_step(view, index, description) do
    key = step_key(view, index)

    view
    |> element("#pipeline-step-before-#{index}-description")
    |> render_change(%{
      "_target" => ["step_description", key],
      "step_description" => %{key => description}
    })
  end

  defp description_text(view, index) do
    view
    |> element("#pipeline-step-before-#{index}-description")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  # The stored steps of Before.
  defp stored_steps(tenant, pipeline) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end

  defp stored_ids(tenant, pipeline), do: tenant |> stored_steps(pipeline) |> Enum.map(& &1["id"])

  test "a new step has its default id at once, counted per plugin; save stores them",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view, "rewrite")
    add_step(view, "transform")
    add_step(view, "transform")

    assert attribute(view, 0, "value") == "rewrite-1"
    assert attribute(view, 1, "value") == "transform-1"
    assert attribute(view, 2, "value") == "transform-2"

    save(view, pipeline)
    assert stored_ids(tenant, pipeline) == ["rewrite-1", "transform-1", "transform-2"]
  end

  test "a stored step shows its id; an edited id is saved; a cleared one shows its placeholder",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [Map.put(@header, "id", "add-header"), @header])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert attribute(view, 0, "value") == "add-header"
    assert attribute(view, 1, "value") == "rewrite-1"

    set_id(view, 1, "")
    assert attribute(view, 1, "value") in [nil, ""]
    # Unchanged settings: save gives it back its stored id.
    assert attribute(view, 1, "placeholder") == "rewrite-1"

    set_id(view, 0, "set-a")
    save(view, pipeline)
    assert stored_ids(tenant, pipeline) == ["set-a", "rewrite-1"]
  end

  describe "renaming a step takes what reads it along" do
    @reader %{
      "id" => "reader",
      "plugin" => "transform",
      "settings" => %{
        "direction" => "request",
        "source" => %{"in" => "steps", "id" => "calc", "output" => "body"},
        "target" => %{"in" => "vars", "name" => "seen"},
        "actions" => []
      }
    }

    defp calc,
      do: %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{
          "direction" => "request",
          "target" => %{"in" => "vars", "name" => "calc"},
          "actions" => []
        }
      }

    defp reader_source(tenant, pipeline),
      do: tenant |> stored_steps(pipeline) |> Enum.at(2) |> get_in(["settings", "source", "id"])

    test "a later step's From follows the new id, through a taken one on the way",
         %{conn: conn, tenant: tenant} do
      other = Map.put(@header, "id", "price")
      pipeline = create_pipeline(tenant, [calc(), other, @reader])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      # Typed a letter at a time: "price" is the other step's, so the
      # references wait there and follow on to "prices".
      for typed <- ["pric", "price", "prices"], do: set_id(view, 0, typed)

      save(view, pipeline)

      assert stored_ids(tenant, pipeline) == ["prices", "price", "reader"]
      assert reader_source(tenant, pipeline) == "prices"
    end

    test "a cleared or invalid id leaves the references as they are",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [calc(), @header, @reader])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      set_id(view, 0, "")
      set_id(view, 0, "Not An Id")
      set_id(view, 0, "calc")
      save(view, pipeline)

      assert reader_source(tenant, pipeline) == "calc"
    end
  end

  # The editing session (feature 055) gives every node its id when it
  # loads the pipeline, the rule a save applies, so the field shows it.
  test "a step stored before steps had ids shows the id save gives it",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [@header])

    Repo.query!(
      ~s|UPDATE pipelines SET "before" = jsonb_set("before", '{0}', ("before" -> 0) - 'id') WHERE id = $1|,
      [Ecto.UUID.dump!(pipeline.id)]
    )

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert attribute(view, 0, "value") == "rewrite-1"

    save(view, pipeline)
    assert stored_ids(tenant, pipeline) == ["rewrite-1"]
  end

  test "an invalid or duplicate id is flagged as typed and refused on save, under the field",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [@header, @header])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    set_id(view, 1, "Not A Slug")

    assert view |> element("#pipeline-step-before-1-id-error") |> render() =~
             "must be letters, digits"

    refute has_element?(view, "#pipeline-step-before-0-id-error")

    set_id(view, 1, "rewrite-1")

    assert view |> element("#pipeline-step-before-1-id-error") |> render() =~
             ~s(Id &quot;rewrite-1&quot; is already used by another step)

    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("#pipeline-step-before-1-id-error") |> render() =~
             "already used by another step"

    # Shown under the id, not among the step's settings errors.
    refute has_element?(view, "#pipeline-step-before-1-errors")
    assert render(view) =~ "The pipeline was not saved: a step needs attention."
    assert stored_ids(tenant, pipeline) == ["rewrite-1", "rewrite-2"]
  end

  test "an id a step in another section has is flagged too", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [@header])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-after")
    |> render_change(%{
      "_target" => ["add_step", "after"],
      "add_step" => %{"after" => "rewrite"}
    })

    # Counted across the sections: the new step, first in After, is the
    # second Rewrite.
    assert view |> element("#pipeline-step-after-0-id") |> render() =~ ~s(value="rewrite-2")

    key =
      view
      |> element("#pipeline-step-after-0-id")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("name")
      |> hd()
      |> then(&(Regex.run(~r/^step_id\[(.+)\]$/, &1) |> List.last()))

    view
    |> element("#pipeline-step-after-0-id")
    |> render_change(%{"_target" => ["step_id", key], "step_id" => %{key => "rewrite-1"}})

    assert has_element?(view, "#pipeline-step-after-0-id-error", "already used")
  end

  test "moving a step keeps its id", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [@header, Map.put(@header, "id", "second")])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-step-before-1-move-up") |> render_click()

    assert attribute(view, 0, "value") == "second"
    assert attribute(view, 1, "value") == "rewrite-1"

    save(view, pipeline)
    assert stored_ids(tenant, pipeline) == ["second", "rewrite-1"]
  end

  describe "Description" do
    test "is saved, shown again, and cleared to nothing", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [@header])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert view |> element("label[for='pipeline-step-before-0-description']") |> render() =~
               "Description"

      assert description_text(view, 0) == ""

      describe_step(view, 0, "  Tags staging\ntraffic  ")
      save(view, pipeline)

      assert [%{"id" => "rewrite-1", "description" => "Tags staging\ntraffic"}] =
               stored_steps(tenant, pipeline)

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert description_text(view, 0) == "Tags staging\ntraffic"

      describe_step(view, 0, "   ")
      save(view, pipeline)
      assert [step] = stored_steps(tenant, pipeline)
      refute Map.has_key?(step, "description")
    end

    test "a description typed just before Save is saved from the submitted form",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [@header])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      key = step_key(view, 0)

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{
          "name" => pipeline.name,
          "host_pattern" => pipeline.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit(%{"step_description" => %{key => "Late"}})

      assert [%{"description" => "Late"}] = stored_steps(tenant, pipeline)
    end

    test "an invalid one is flagged as typed and refused on save, under the field",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [@header])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      describe_step(view, 0, "tab\there")

      assert view |> element("#pipeline-step-before-0-description-error") |> render() =~
               "Description must not contain control characters"

      capture_log(fn -> save(view, pipeline) end)

      assert view |> element("#pipeline-step-before-0-description-error") |> render() =~
               "control characters"

      refute has_element?(view, "#pipeline-step-before-0-errors")
      refute has_element?(view, "#pipeline-step-before-0-id-error")
      assert [step] = stored_steps(tenant, pipeline)
      refute Map.has_key?(step, "description")
    end
  end

  describe "Id & description section" do
    defp section(view, index),
      do:
        view
        |> element("#pipeline-step-before-#{index}-meta")
        |> render()
        |> LazyHTML.from_fragment()

    defp attr(doc, selector, name) do
      case doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name) do
        [value] -> value
        [] -> nil
      end
    end

    test "is collapsed by default; the header names the step id; the toggle opens it client-side",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [Map.put(@header, "id", "add-header"), @header])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert view |> element("#pipeline-step-before-0-title") |> render() =~
               "1. add-header · Rewrite"

      assert view |> element("#pipeline-step-before-1-title") |> render() =~
               "2. rewrite-1 · Rewrite"

      doc = section(view, 0)
      assert attr(doc, "#pipeline-step-before-0-meta", "data-error") == nil
      assert attr(doc, "#pipeline-step-before-0-meta-toggle", "aria-expanded") == "false"

      assert attr(doc, "#pipeline-step-before-0-meta-fields", "class") =~
               ~r/(^|\s)hidden(\s|$)/

      # The toggle is a client-side JS command on the section, no event.
      click = attr(doc, "#pipeline-step-before-0-meta-toggle", "phx-click")
      assert click =~ "toggle_attr"
      assert click =~ "data-open"
      assert click =~ "#pipeline-step-before-0-meta"
      refute click =~ "push"

      # The inputs keep their ids inside the section.
      assert has_element?(
               view,
               "#pipeline-step-before-0-meta-fields #pipeline-step-before-0-id"
             )

      assert has_element?(
               view,
               "#pipeline-step-before-0-meta-fields #pipeline-step-before-0-description"
             )
    end

    test "opens on its own while a field has an error, typed or from a save",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [@header, @header])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      set_id(view, 1, "rewrite-1")
      doc = section(view, 1)
      assert attr(doc, "#pipeline-step-before-1-meta", "data-error") == "true"
      assert attr(doc, "#pipeline-step-before-1-meta-toggle", "aria-expanded") == "true"
      assert attr(section(view, 0), "#pipeline-step-before-0-meta", "data-error") == nil

      # Fixed: no longer forced open (a focused field keeps it shown).
      set_id(view, 1, "second")
      assert attr(section(view, 1), "#pipeline-step-before-1-meta", "data-error") == nil

      describe_step(view, 0, "tab\there")
      assert attr(section(view, 0), "#pipeline-step-before-0-meta", "data-error") == "true"
      # The header shows the id as typed.
      assert view |> element("#pipeline-step-before-1-title") |> render() =~
               "2. second · Rewrite"
    end

    test "a refused save opens the section of the step it names", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, [@header])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      key = step_key(view, 0)

      # Sent with the form only, so the live check never saw it.
      capture_log(fn ->
        view
        |> form("#pipeline-editor-form", %{
          "pipeline" => %{
            "name" => pipeline.name,
            "host_pattern" => pipeline.host_pattern,
            "priority" => "50"
          }
        })
        |> render_submit(%{"step_id" => %{key => "Bad Id"}})
      end)

      assert attr(section(view, 0), "#pipeline-step-before-0-meta", "data-error") == "true"

      assert view |> element("#pipeline-step-before-0-id-error") |> render() =~
               "must be letters, digits"
    end
  end
end
