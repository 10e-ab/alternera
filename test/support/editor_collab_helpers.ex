defmodule AlterneraWeb.EditorCollabHelpers do
  @moduledoc """
  The setup and helpers of the collaborative pipeline editor tests
  (`AlterneraWeb.PipelinesLive.EditorCollabTest`,
  `AlterneraWeb.PipelinesLive.EditorCollabChangesTest`,
  `AlterneraWeb.PipelinesLive.EditorCollabActivityTest` and
  `AlterneraWeb.PipelinesLive.EditorCollabSignalsTest`). The tests live in
  four files so that ExUnit runs them side by side: each test mounts the
  flow page two or more times, and one module's tests run one after
  another.

  Ada and Bob are tenant admins, Vic a log viewer. Focus and blur are
  what the `EditingFocus` hook pushes (`render_hook` on the form that
  carries it); a change to a field that is disabled on the page is pushed
  at the editor with `with_target/2`, as a page could send it.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Sessions
  alias Alternera.Licensing
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor
  alias AlterneraWeb.PipelinesLive.Editor

  @endpoint AlterneraWeb.Endpoint

  @tag_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }
  @script_step %{
    "id" => "script-1",
    "plugin" => "script",
    "settings" => %{"language" => "lua", "source" => "return res.body"}
  }
  @answer_step %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}

  @doc """
  A tenant with Ada, Bob (tenant admins) and Vic (a log viewer) signed in on
  connections of their own, and a pipeline of three steps (`tag`,
  `script-1`, `answer`) whose editing session is stopped when the test ends.
  """
  def setup_editor_collab(%{conn: conn}) do
    tenant = create_tenant(%{name: "Editor Collab #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada", current_tenant_id: tenant.id})
    bob = create_user(%{name: "Bob", current_tenant_id: tenant.id})
    vic = create_user(%{name: "Vic", current_tenant_id: tenant.id})
    MaskingFixtures.set_role_unannounced(vic, tenant, "log_viewer")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Collab Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "collab.example.com",
        before: [@tag_step, @script_step, @answer_step]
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
     ada_user: ada,
     bob: log_in_user(build_conn(), bob),
     vic: log_in_user(build_conn(), vic),
     tenant: tenant,
     pipeline: pipeline,
     key: key}
  end

  def gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  # The pipelines list behind the editor is read on the socket after the
  # first render; let it land, so the page is idle when the test drives the
  # editor and a session update forwarded to the editor is not overtaken by
  # the test's next call.
  def open(conn, ctx) do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    render(view)
    Process.put(:collab_pages, [view.pid | Process.get(:collab_pages, [])])
    view
  end

  # Waits until the session has handled what it was sent, then until every
  # page this test opened has handled what the session sent it. A page
  # hands a session update to its editor with a `send_update`, a message to
  # itself: a render that reached the page before the page read the
  # session's message would be served ahead of that `send_update`, and
  # under a loaded suite that showed the editor one update behind. Once
  # the page has answered here, the `send_update` is ahead of any render.
  def settle(ctx) do
    _ = :sys.get_state(Sessions.lookup(ctx.key))

    # A page closed since (scenario 8's killed tab) has nothing to deliver.
    for pid <- Process.get(:collab_pages, []), Process.alive?(pid), do: :sys.get_state(pid)

    :ok
  end

  def draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: ctx.pipeline.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  def step(ctx, id), do: Enum.find(draft(ctx).document["before"], &(&1["id"] == id))

  def focus(view, node, field) do
    view
    |> element("#pipeline-editor-form")
    |> render_hook("editing_focus", %{"node" => node, "field" => field})
  end

  def blur(view),
    do: view |> element("#pipeline-editor-form") |> render_hook("editing_blur", %{})

  def node_key(view, card) do
    [_, key] = Regex.run(~r/data-node-key="([^"]+)"/, view |> element("##{card}") |> render())
    key
  end

  def type_description(view, card, value) do
    key = node_key(view, card)

    view
    |> element("##{card}-description")
    |> render_change(%{
      "_target" => ["step_description", key],
      "step_description" => %{key => value}
    })
  end

  # A change to a field the page shows disabled, pushed at the editor.
  def push_description(view, card, value) do
    key = node_key(view, card)

    view
    |> with_target("[id^='pipeline-editor-component-']")
    |> render_change("set_step_description", %{
      "_target" => ["step_description", key],
      "step_description" => %{key => value}
    })
  end

  # What the EditingFocus hook pushes for this participant's pointer or caret.
  def cursor(view, kind, position) do
    view
    |> element("#pipeline-editor-form")
    |> render_hook("editing_cursor", %{"kind" => kind, "position" => position})
  end

  def add_step(view) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })
  end

  # With the `_target` a browser sends: without one the editor takes every
  # posted field (`EditingPostedFields.take/3`), and this participant's form may
  # still hold a value another participant has just changed.
  def set_host(view, host) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"host_pattern" => host}})
    |> render_change(%{"_target" => ["pipeline", "host_pattern"]})
  end

  # True once `check` is, polling every 20 ms for up to two seconds.
  def eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  # The `li` rows of the Activity panel.
  def activity_rows(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#editing-activity li")
    |> Enum.count()
  end

  def count_matches(text, regex), do: length(Regex.scan(regex, text))

  # The DOM id of the card of the node `id`.
  def card_of(view, id) do
    [card] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-pipeline-step][data-editing-node='#{id}']")
      |> LazyHTML.attribute("id")

    card
  end

  def editing_node_of(view, selector) do
    [node] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("data-editing-node")

    node
  end

  # A pipeline of its own: `tag`, a choice `pick` with one branch holding
  # the step `get`, and `answer`.
  def with_choice(ctx) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "Choice Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "choice.example.com",
        before: [
          @tag_step,
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "id" => "gets",
                "when" => [%{"type" => "method", "value" => "GET"}],
                "steps" => [Map.put(@tag_step, "id", "get")]
              }
            ]
          },
          @answer_step
        ]
      })
      |> Ash.create!(authorize?: false)

    key = Sessions.key(ctx.tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{ctx | pipeline: pipeline, key: key}
  end

  # The list key of the first branch of the choice in `card`.
  def branch_list_key(view, card) do
    [_, key] =
      Regex.run(
        ~r/data-node-list="([^"]+)"/,
        view |> element("##{card}-card-body") |> render()
      )

    key
  end
end
