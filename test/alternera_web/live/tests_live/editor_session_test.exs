defmodule AlterneraWeb.TestsLive.EditorSessionTest do
  @moduledoc """
  The tests editor as a participant of its editing session (feature 055, phase
  4): the working copy is a draft that survives a reload, Save keeps the
  editor open, a new test opens again at its edit route, a save made
  elsewhere is announced and blocks Save until someone takes it or
  overwrites it, and Close asks while the draft has unsaved changes.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.SystemActor
  alias Alternera.Testing.Test

  # The editor component sends its save or close to the page, which
  # patches in its own handle_info after the click or submit has returned:
  # under a busy suite that can take longer than the default 100 ms.
  @patch_timeout 2_000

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

  defp open(ctx), do: elem(live(ctx.conn, "/tests/#{ctx.mock.id}/edit"), 1)

  defp draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.mock.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  defp stored(ctx), do: Ash.get!(Test, ctx.mock.id, authorize?: false, tenant: ctx.tenant.id)

  defp type_name(view, name) do
    view
    |> form("#test-editor-form", %{"test" => %{"name" => name}})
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
    assert again |> element("#test_name") |> render() =~ "Renamed in the draft"

    # Inside one stable element with its placeholder, so their swap never
    # moves the columns (a moved element loses its scroll position).
    assert has_element?(
             again,
             "#test-editing-draft-line > #test-editing-draft-note",
             "Unsaved changes are kept as a draft until you save or discard them."
           )

    # Nothing was saved.
    assert stored(ctx).name == ctx.mock.name
  end

  test "Save keeps the editor open and leaves a clean draft", ctx do
    view = open(ctx)
    type_name(view, "Saved together")

    view |> form("#test-editor-form") |> render_submit()

    assert stored(ctx).name == "Saved together"
    assert has_element?(view, "#test-editor-form")
    settle(ctx)
    refute has_element?(view, "#test-editing-draft-note")
    refute draft(ctx).dirty
    # The stored conditions are left as they were: the save writes what
    # the draft changed.
    assert stored(ctx).conditions == ctx.mock.conditions
  end

  test "Save and close saves and returns to the list", ctx do
    view = open(ctx)
    type_name(view, "Saved and closed")

    view |> form("#test-editor-form") |> render_submit(%{"close" => "true"})

    assert_patch(view, @patch_timeout)
    assert stored(ctx).name == "Saved and closed"
  end

  test "a new test patches to its own edit route and a session of its own", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tests/new?type=mock&return_to=/tests")

    view
    |> form("#test-editor-form", %{"test" => %{"name" => "Brand new mock"}})
    |> render_submit()

    path = assert_patch(view, @patch_timeout)
    assert [_, id] = Regex.run(~r{/tests/([0-9a-f-]+)/edit}, path)
    assert path =~ "return_to="
    assert Ash.get!(Test, id, authorize?: false, tenant: ctx.tenant.id).name == "Brand new mock"
    assert_push_event(view, "notification", %{message: "Test created successfully"})

    assert has_element?(view, "#test-editor-form")
    assert view |> element("#test_name") |> render() =~ "Brand new mock"

    key = Sessions.key(ctx.tenant.id, :test, id)
    assert Sessions.lookup(key)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)
  end

  test "a save made elsewhere is announced; Save is refused; Take theirs loads it", ctx do
    view = open(ctx)
    type_name(view, "Mine")

    save_elsewhere(ctx, %{name: "Theirs"})
    await_element(view, "#test-editing-diverged")
    assert render(view) =~ "Saved outside this editor"
    assert has_element?(view, "#test-editing-diverged")

    view |> form("#test-editor-form") |> render_submit()
    assert stored(ctx).name == "Theirs"
    assert has_element?(view, "#test-editing-diverged")

    view |> element("#test-editing-take-theirs") |> render_click()
    view |> element("#test-editing-take-theirs-confirm") |> render_click()
    refute has_element?(view, "#test-editing-diverged")
    assert view |> element("#test_name") |> render() =~ "Theirs"
  end

  test "Overwrite saves the editor's version over the one saved elsewhere", ctx do
    view = open(ctx)
    type_name(view, "Mine")
    save_elsewhere(ctx, %{name: "Theirs"})
    await_element(view, "#test-editing-overwrite")

    view |> element("#test-editing-overwrite") |> render_click()
    view |> element("#test-editing-overwrite-confirm") |> render_click()

    assert stored(ctx).name == "Mine"
    refute has_element?(view, "#test-editing-diverged")
  end

  test "Take theirs and Overwrite ask in the callout first; Cancel takes the question back",
       ctx do
    view = open(ctx)
    type_name(view, "Mine")
    save_elsewhere(ctx, %{name: "Theirs"})

    refute has_element?(view, "#test-editing-take-theirs[data-confirm]")
    refute has_element?(view, "#test-editing-overwrite[data-confirm]")

    view |> element("#test-editing-take-theirs") |> render_click()
    assert has_element?(view, "#test-editing-resolve-confirm", "will be lost")
    refute has_element?(view, "#test-editing-take-theirs")

    view |> element("#test-editing-resolve-cancel") |> render_click()
    assert has_element?(view, "#test-editing-take-theirs")

    view |> element("#test-editing-overwrite") |> render_click()
    assert has_element?(view, "#test-editing-resolve-confirm", "theirs stays in History")
    assert stored(ctx).name == "Theirs"
  end

  test "Discard draft asks on the note's line first; Yes puts the draft back on the stored test",
       ctx do
    view = open(ctx)
    refute has_element?(view, "#test-editing-discard")
    type_name(view, "Mine")
    settle(ctx)
    refute has_element?(view, "#test-editing-discard[data-confirm]")

    view |> element("#test-editing-discard") |> render_click()
    assert has_element?(view, "#test-editing-discard-question", "lost for everyone")
    view |> element("#test-editing-discard-cancel") |> render_click()
    assert draft(ctx).dirty

    view |> element("#test-editing-discard") |> render_click()
    view |> element("#test-editing-discard-confirm") |> render_click()
    settle(ctx)

    refute draft(ctx).dirty
    assert view |> element("#test_name") |> render() =~ ctx.mock.name
    refute has_element?(view, "#test-editing-draft-note")
  end

  describe "Close" do
    test "with no unsaved changes closes at once", ctx do
      view = open(ctx)
      view |> element("#test-editor-cancel", "Close") |> render_click()
      assert_patch(view, @patch_timeout)
    end

    test "with unsaved changes asks; Keep editing stays; Close and keep the draft keeps it",
         ctx do
      view = open(ctx)
      type_name(view, "Kept in the draft")
      settle(ctx)

      view |> element("#test-editor-cancel") |> render_click()
      assert has_element?(view, "#test-editor-close-warning", "unsaved changes")
      assert has_element?(view, "#test-editor-close-stay", "Keep editing")
      assert has_element?(view, "#test-editor-close-keep", "Close and keep the draft")
      assert has_element?(view, "#test-editor-close-discard", "Discard and close")
      assert has_element?(view, "#test-editor-close-save", "Save and close")
      refute has_element?(view, "#test-editor-save")

      view |> element("#test-editor-close-stay") |> render_click()
      refute has_element?(view, "#test-editor-close-warning")
      assert has_element?(view, "#test-editor-cancel")

      view |> element("#test-editor-cancel") |> render_click()
      view |> element("#test-editor-close-keep") |> render_click()
      assert_patch(view, @patch_timeout)

      assert draft(ctx).dirty
      assert stored(ctx).name == ctx.mock.name
    end

    test "with unsaved changes, Save and close saves and closes", ctx do
      view = open(ctx)
      type_name(view, "Saved on the way out")
      settle(ctx)

      view |> element("#test-editor-cancel") |> render_click()

      assert has_element?(
               view,
               "#test-editor-close-save[type='submit'][form='test-editor-form'][name='close'][value='true']"
             )

      view |> form("#test-editor-form") |> render_submit(%{"close" => "true"})

      assert_patch(view, @patch_timeout)
      assert stored(ctx).name == "Saved on the way out"
      refute draft(ctx).dirty
    end

    test "with unsaved changes, Discard and close drops the draft and closes", ctx do
      view = open(ctx)
      type_name(view, "Thrown away")
      settle(ctx)

      view |> element("#test-editor-cancel") |> render_click()
      assert has_element?(view, "#test-editor-close-warning", "discard them for everyone")

      view |> element("#test-editor-close-discard") |> render_click()
      assert_patch(view, @patch_timeout)
      assert_push_event(view, "notification", %{message: "Unsaved changes discarded"})

      refute draft(ctx).dirty
      assert stored(ctx).name == ctx.mock.name
    end

    test "a new test's note and close warning offer no draft to keep", ctx do
      {:ok, view, _html} = live(ctx.conn, "/tests/new?type=mock")
      type_name(view, "Never saved")

      assert has_element?(
               view,
               "#test-editing-draft-note",
               "Not saved yet: Save creates the test."
             )

      view |> element("#test-editor-cancel") |> render_click()

      assert has_element?(
               view,
               "#test-editor-close-warning",
               "This test is not saved yet. Save it, or discard it."
             )

      refute has_element?(view, "#test-editor-close-keep")
      assert has_element?(view, "#test-editor-close-discard")

      view |> element("#test-editor-close-discard") |> render_click()
      assert_patch(view, @patch_timeout)

      refute ctx.tenant.id
             |> Sessions.drafts(:test)
             |> Map.keys()
             |> Enum.any?(&String.starts_with?(to_string(&1), "new:"))
    end

    test "once the draft is saved there is nothing left to ask", ctx do
      view = open(ctx)
      type_name(view, "Saved, then closed")
      view |> form("#test-editor-form") |> render_submit()
      settle(ctx)
      assert has_element?(view, "#test-editor-form")

      view |> element("#test-editor-cancel") |> render_click()
      assert_patch(view, @patch_timeout)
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
