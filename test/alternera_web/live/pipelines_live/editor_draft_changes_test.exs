defmodule AlterneraWeb.PipelinesLive.EditorDraftChangesTest do
  @moduledoc """
  The pipeline editor's *Changes in this draft* panel
  (`#editing-draft-changes`, `PipelinesLive.EditingPanels.changes/1`):
  what the draft changes against the stored pipeline, as the editing
  session sends it (`{:changes, items}`, `Editing.DraftDiff`), with the
  values and who changed each item, for both editors on the session; and
  empty again after a save.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.EditingPanels
  alias AlterneraWeb.PipelinesLive.Editor

  @tag_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }
  @answer_step %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}

  @tag_card "pipeline-step-before-0"
  @answer_card "pipeline-step-before-1"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Draft Changes #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada", current_tenant_id: tenant.id})
    bob = create_user(%{name: "Bob", current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Changes Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "changes.example.com",
        before: [@tag_step, @answer_step]
      })
      |> Ash.create!(actor: ada)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    Alternera.LogLevelHelpers.raise_module_level(Editor, :warning)

    {:ok,
     ada: log_in_user(conn, ada),
     bob: log_in_user(build_conn(), bob),
     tenant: tenant,
     pipeline: pipeline,
     key: key}
  end

  # The pipelines list behind the editor is read on the socket after the
  # first render; let it land, so the page is idle when the test drives the
  # editor and a session update forwarded to the editor is not overtaken by
  # the test's next call.
  defp open(conn, ctx) do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    render(view)
    view
  end

  defp settle(ctx) do
    _ = :sys.get_state(Sessions.lookup(ctx.key))
    :ok
  end

  defp node_key(view, card) do
    [_, key] = Regex.run(~r/data-node-key="([^"]+)"/, view |> element("##{card}") |> render())
    key
  end

  defp type_description(view, card, value) do
    key = node_key(view, card)

    view
    |> element("##{card}-description")
    |> render_change(%{
      "_target" => ["step_description", key],
      "step_description" => %{key => value}
    })
  end

  defp set_host(view, host) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"host_pattern" => host}})
    |> render_change()
  end

  test "nothing changed: no panel", ctx do
    a = open(ctx.ada, ctx)
    settle(ctx)
    _ = render(a)
    refute has_element?(a, "#editing-draft-changes")
    assert has_element?(a, "#editing-activity")
  end

  test "a pipeline field: its label, old and new value, who and when, for both", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    set_host(a, "moved.example.com")
    settle(ctx)

    row = "#editing-change-changed_meta_host_pattern"

    for view <- [a, b] do
      _ = render(view)
      assert has_element?(view, "#editing-draft-changes", "Changes in this draft")
      assert has_element?(view, "#editing-draft-changes-count", "1")
      assert has_element?(view, "#{row}-what", "Host pattern")
      assert has_element?(view, "#{row}-values .line-through", "changes.example.com")
      assert has_element?(view, "#{row}-values", "moved.example.com")
      assert has_element?(view, "#{row} [data-change-by='Ada']")
      assert has_element?(view, "#{row} time", "just now")
    end

    # The panel sits above the Activity panel.
    html = render(b)

    assert :binary.match(html, ~s(id="editing-draft-changes")) <
             :binary.match(html, ~s(id="editing-activity"))
  end

  test "an added step, a setting and a long value, then a save empties it", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    a
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })

    settle(ctx)

    # What the Respond editor hands the pipeline editor for a new status.
    Phoenix.LiveView.send_update(b.pid, Editor,
      id: "flow-parallel-#{ctx.pipeline.id}",
      step_settings_changed: {node_key(b, @answer_card), %{"status" => 201}}
    )

    _ = render(b)
    settle(ctx)

    type_description(b, @tag_card, "first line\nsecond line")
    settle(ctx)
    type_description(a, @tag_card, "first line\nsecond line, by ada")
    settle(ctx)
    _ = render(b)

    assert has_element?(
             b,
             "#editing-draft-changes li[data-change-kind='added']",
             "added to Before"
           )

    setting = "#editing-change-changed_answer_settings_status"
    assert has_element?(b, "#{setting}-what code", "answer")
    assert has_element?(b, "#{setting}-what", "setting")
    assert has_element?(b, "#{setting}-values", "200")
    assert has_element?(b, "#{setting}-values", "201")
    assert has_element?(b, "#{setting} [data-change-by='Bob']")

    # Two lines: behind Show diff, with both who typed in it.
    description = "#editing-change-changed_tag_description"
    refute has_element?(b, "#{description}-values")
    refute has_element?(b, "#{description}-diff")
    assert has_element?(b, "#{description} [data-change-by='Bob']")
    assert has_element?(b, "#{description} [data-change-by='Ada']")

    b |> element("#{description}-toggle", "Show diff") |> render_click()
    assert has_element?(b, "#{description}-diff", "second line, by ada")
    assert has_element?(b, "#{description}-toggle", "Hide diff")
    # Only for this editor.
    refute has_element?(a, "#{description}-diff")

    b |> element("#{description}-toggle") |> render_click()
    refute has_element?(b, "#{description}-diff")

    a |> form("#pipeline-editor-form") |> render_submit()
    settle(ctx)

    for view <- [a, b] do
      _ = render(view)
      refute has_element?(view, "#editing-draft-changes")
    end
  end

  describe "what an item says" do
    test "nodes, labels and the linked exchange" do
      text = fn item -> item |> EditingPanels.what() |> Enum.map_join(&elem(&1, 1)) end

      assert text.(%{node: "meta", field: "source_exchange_id", kind: :changed}) ==
               "Connected exchange"

      assert text.(%{node: "labels", field: "team", kind: :changed}) == "Label team"
      assert text.(%{node: "match", field: "conditions", kind: :changed}) == "Match conditions"

      assert text.(%{kind: :removed, node: "tag", field: nil, from: "after", to: nil}) ==
               "tag removed from After"

      assert text.(%{
               kind: :moved,
               node: "tag",
               field: nil,
               from: "before",
               to: "choice-1 / branch:0"
             }) == "tag moved from Before to choice-1 / branch 1"

      assert text.(%{kind: :renamed, node: "tagger", field: "id", from: "tag", to: "tagger"}) ==
               "tag renamed to tagger"

      assert text.(%{kind: :changed, node: "call-1", field: "settings.url"}) ==
               "call-1 setting url"

      assert text.(%{kind: :changed, node: "tag", field: "description"}) == "tag description"
    end

    test "the Activity groups keep their id while they grow" do
      entry = fn rev ->
        %{
          "by" => "Ada",
          "type" => "set_node",
          "target" => "tag",
          "field" => "description",
          "rev" => rev,
          "at" => "2026-10-17T10:00:0#{rev}Z"
        }
      end

      [one] = EditingPanels.groups([entry.(1), entry.(2)])
      [again] = EditingPanels.groups([entry.(1), entry.(2), entry.(3)])
      assert one.id == again.id
      assert again.count == 3
      assert again.entry["rev"] == 3
    end
  end
end
