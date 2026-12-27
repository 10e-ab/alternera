defmodule AlterneraWeb.TestsLive.EditorSessionTest do
  @moduledoc """
  The tests editor as a participant of its editing session (feature 055, phase
  4): the working copy is a draft that survives a reload, Save keeps the
  editor open, and a save made elsewhere is announced and blocks Save until
  someone takes it or overwrites it. Closing over unsaved changes is in
  `AlterneraWeb.WorkbenchTestEditorTest`.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.SystemActor
  alias Alternera.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test session #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Session mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        host_pattern: "session.example.com",
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, mock.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, ada: ada, mock: mock, key: key}
  end

  defp open(ctx), do: elem(live_test_editor(ctx.conn, "/tests/#{ctx.mock.id}/edit"), 1)

  defp draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.mock.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  defp stored(ctx), do: Ash.get!(Test, ctx.mock.id, authorize?: false, tenant: ctx.tenant.id)

  defp type_name(view, name) do
    view
    |> form("#p0-test-editor-form", %{"test" => %{"name" => name}})
    |> render_change()
  end

  defp settle(ctx) do
    _ = :sys.get_state(Sessions.lookup(ctx.key))
    :ok
  end

  defp save_elsewhere(ctx, attrs) do
    ctx.mock
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update!(actor: ctx.ada, tenant: ctx.tenant.id)

    settle(ctx)
  end

  test "opening the editor starts a session and a clean draft", ctx do
    _view = open(ctx)

    assert Sessions.lookup(ctx.key)
    assert %Draft{rev: 0, dirty: false} = draft(ctx)
  end

  test "an edit is written to the draft and is there when the editor opens again", ctx do
    view = open(ctx)
    type_name(view, "Renamed in the draft")

    assert draft(ctx).dirty
    assert draft(ctx).document["name"] == "Renamed in the draft"
    assert [%{"type" => "set_field", "field" => "name", "by" => "Ada"}] = draft(ctx).log

    again = open(ctx)
    assert again |> element("#p0-test_name") |> render() =~ "Renamed in the draft"

    # Inside one stable element with its placeholder, so their swap never
    # moves the columns (a moved element loses its scroll position).
    assert has_element?(
             again,
             "#p0-test-editing-draft-line > #p0-test-editing-draft-note",
             "Unsaved changes are kept as a draft until you save or discard them."
           )

    # Nothing was saved.
    assert stored(ctx).name == ctx.mock.name
  end

  test "Save keeps the editor open and leaves a clean draft", ctx do
    view = open(ctx)
    type_name(view, "Saved together")

    view |> form("#p0-test-editor-form") |> render_submit()

    assert stored(ctx).name == "Saved together"
    assert has_element?(view, "#p0-test-editor-form")
    settle(ctx)
    refute has_element?(view, "#p0-test-editing-draft-note")
    refute draft(ctx).dirty
    # The stored conditions are left as they were: the save writes what
    # the draft changed.
    assert stored(ctx).conditions == ctx.mock.conditions
  end

  test "a save made elsewhere is announced; Save is refused; Take theirs loads it", ctx do
    view = open(ctx)
    type_name(view, "Mine")

    save_elsewhere(ctx, %{name: "Theirs"})
    await_element(view, "#p0-test-editing-diverged")
    assert render(view) =~ "Saved outside this editor"
    assert has_element?(view, "#p0-test-editing-diverged")

    view |> form("#p0-test-editor-form") |> render_submit()
    assert stored(ctx).name == "Theirs"
    assert has_element?(view, "#p0-test-editing-diverged")

    view |> element("#p0-test-editing-take-theirs") |> render_click()
    view |> element("#p0-test-editing-take-theirs-confirm") |> render_click()
    refute has_element?(view, "#p0-test-editing-diverged")
    assert view |> element("#p0-test_name") |> render() =~ "Theirs"
  end

  test "Overwrite saves the editor's version over the one saved elsewhere", ctx do
    view = open(ctx)
    type_name(view, "Mine")
    save_elsewhere(ctx, %{name: "Theirs"})
    await_element(view, "#p0-test-editing-overwrite")

    view |> element("#p0-test-editing-overwrite") |> render_click()
    view |> element("#p0-test-editing-overwrite-confirm") |> render_click()

    assert stored(ctx).name == "Mine"
    refute has_element?(view, "#p0-test-editing-diverged")
  end

  test "Take theirs and Overwrite ask in the callout first; Cancel takes the question back",
       ctx do
    view = open(ctx)
    type_name(view, "Mine")
    save_elsewhere(ctx, %{name: "Theirs"})

    refute has_element?(view, "#p0-test-editing-take-theirs[data-confirm]")
    refute has_element?(view, "#p0-test-editing-overwrite[data-confirm]")

    view |> element("#p0-test-editing-take-theirs") |> render_click()
    assert has_element?(view, "#p0-test-editing-resolve-confirm", "will be lost")
    refute has_element?(view, "#p0-test-editing-take-theirs")

    view |> element("#p0-test-editing-resolve-cancel") |> render_click()
    assert has_element?(view, "#p0-test-editing-take-theirs")

    view |> element("#p0-test-editing-overwrite") |> render_click()
    assert has_element?(view, "#p0-test-editing-resolve-confirm", "theirs stays in History")
    assert stored(ctx).name == "Theirs"
  end

  test "Discard draft asks on the note's line first; Yes puts the draft back on the stored test",
       ctx do
    view = open(ctx)
    refute has_element?(view, "#p0-test-editing-discard")
    type_name(view, "Mine")
    settle(ctx)
    refute has_element?(view, "#p0-test-editing-discard[data-confirm]")

    view |> element("#p0-test-editing-discard") |> render_click()
    assert has_element?(view, "#p0-test-editing-discard-question", "lost for everyone")
    view |> element("#p0-test-editing-discard-cancel") |> render_click()
    assert draft(ctx).dirty

    view |> element("#p0-test-editing-discard") |> render_click()
    view |> element("#p0-test-editing-discard-confirm") |> render_click()
    settle(ctx)

    refute draft(ctx).dirty
    assert view |> element("#p0-test_name") |> render() =~ ctx.mock.name
    refute has_element?(view, "#p0-test-editing-draft-note")
  end

  describe "Close" do
    test "once the draft is saved there is nothing left to ask", ctx do
      view = open(ctx)
      type_name(view, "Saved, then closed")
      view |> form("#p0-test-editor-form") |> render_submit()
      settle(ctx)
      assert has_element?(view, "#p0-test-editor-form")

      view |> element("#workbench-close") |> render_click()
      refute has_element?(view, "#wb-test-editor-close-warning")
      refute has_element?(view, "#p0-test-editor-form")
    end
  end

  # Renders until `selector` shows (up to two seconds): a session's message
  # reaches the view, and through `send_update` its component, after the
  # call that caused it returns.
  defp await_element(view, selector, tries \\ 100) do
    _ = render(view)

    cond do
      has_element?(view, selector) ->
        :ok

      tries == 0 ->
        flunk("#{selector} did not show")

      true ->
        Process.sleep(20)
        await_element(view, selector, tries - 1)
    end
  end
end
