defmodule AlterneraProxyWeb.PipelinesLive.EditorPatchNavigationTest do
  @moduledoc """
  Moving from one pipeline's editor to another's stays on the page: both are
  `PipelinesLive.Index`'s, so the modal's links, a close back to the editor
  it opened from and the modal stack's strip use a live patch, not a
  navigation (`Live.Shared.ModalEditorNav`). The editor left behind leaves
  its editing session, since a live component has no unmount and the
  LiveView it belonged to lives on.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.Live.Shared.ModalEditorNav
  alias AlterneraProxyWeb.PipelinesLive.Index

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Editor patch #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        name: "Ada",
        email: "editor_patch_#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    callee = create_pipeline(tenant, "Greet", %{})

    caller =
      create_pipeline(tenant, "Caller", %{
        before: [
          %{"id" => "call-greet", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
        ]
      })

    on_exit(fn ->
      for pipeline <- [caller, callee],
          pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)),
          do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, caller: caller, callee: callee}
  end

  defp create_pipeline(tenant, name, sections) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}.example.com",
          priority: 50,
          before: [],
          implementation: [%{"id" => "next", "plugin" => "continue"}],
          after: []
        },
        sections
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # The clients in a pipeline's editing session, once it has handled what
  # it was sent.
  defp clients(tenant, pipeline) do
    case Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)) do
      nil -> []
      pid -> Session.snapshot(pid).clients
    end
  end

  defp edit_path(pipeline, query \\ %{}) do
    if query == %{},
      do: "/pipelines/#{pipeline.id}/edit",
      else: "/pipelines/#{pipeline.id}/edit?" <> URI.encode_query(query)
  end

  defp stack_key(view, pipeline),
    do:
      has_element?(view, "#pipeline-editor-modal-stack[data-stack-key='pipeline:#{pipeline.id}']")

  test "the strip lists the routes the page can patch to", %{conn: conn, caller: caller} do
    {:ok, view, _html} = live(conn, edit_path(caller))

    assert has_element?(
             view,
             "#pipeline-editor-modal-stack[data-stack-patch~='/pipelines/:id/edit']" <>
               "[data-stack-patch~='/pipelines/new'][data-stack-patch~='/pipelines']"
           )

    assert "/pipelines/:id/edit" in ModalEditorNav.live_paths(Index)
    refute "/tests/:id/edit" in ModalEditorNav.live_paths(Index)
  end

  test "the Call step's Edit is a patch link to the callee's editor, and following it stays on the page",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, edit_path(ctx.caller))
    _ = render(view)
    assert [_one] = clients(ctx.tenant, ctx.caller)

    link = "##{@card}-pipeline-edit"
    assert has_element?(view, "#{link}[data-phx-link='patch'][data-return-to-current]")

    view |> element(link) |> render_click()
    assert_patch(view, edit_path(ctx.callee))

    assert stack_key(view, ctx.callee)
    assert has_element?(view, "#pipeline-editor-form")
    _ = render(view)

    # The caller's editor is gone from the page, and from its session.
    assert clients(ctx.tenant, ctx.caller) == []
    assert [_one] = clients(ctx.tenant, ctx.callee)
  end

  test "a patch from one editor to another swaps the editor and its session",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, edit_path(ctx.caller))
    _ = render(view)
    assert [_] = clients(ctx.tenant, ctx.caller)

    render_patch(view, edit_path(ctx.callee, %{"return_to" => edit_path(ctx.caller)}))

    assert stack_key(view, ctx.callee)
    refute stack_key(view, ctx.caller)

    # The component's root names its pipeline, so the client replaces the
    # editor rather than morphing the caller's root into the callee's.
    assert has_element?(view, "#pipeline-editor-component-#{ctx.callee.id} > #pipeline-editor")
    refute has_element?(view, "#pipeline-editor-component-#{ctx.caller.id}")
    _ = render(view)
    assert clients(ctx.tenant, ctx.caller) == []
    assert [_] = clients(ctx.tenant, ctx.callee)

    # A patch that stays on the same editor keeps its session.
    render_patch(view, edit_path(ctx.callee, %{"return_to" => edit_path(ctx.caller), "x" => "1"}))
    _ = render(view)
    assert [_] = clients(ctx.tenant, ctx.callee)
  end

  test "Close on the editor opened from another patches back to that one",
       %{conn: conn} = ctx do
    {:ok, view, _html} =
      live(conn, edit_path(ctx.callee, %{"return_to" => edit_path(ctx.caller)}))

    _ = render(view)
    assert [_] = clients(ctx.tenant, ctx.callee)

    view |> element("#pipeline-editor-cancel") |> render_click()
    assert_patch(view, edit_path(ctx.caller))

    assert stack_key(view, ctx.caller)
    assert has_element?(view, "#pipeline-editor-form")
    _ = render(view)
    assert clients(ctx.tenant, ctx.callee) == []
    assert [_] = clients(ctx.tenant, ctx.caller)
  end

  test "Close back to the list patches and leaves the session", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, edit_path(ctx.caller))
    _ = render(view)

    view |> element("#pipeline-editor-cancel") |> render_click()
    assert_patch(view, "/pipelines")

    refute has_element?(view, "#pipeline-editor-modal")
    _ = render(view)
    assert clients(ctx.tenant, ctx.caller) == []
  end

  test "Close to another LiveView's page navigates", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, edit_path(ctx.caller, %{"return_to" => "/monitor"}))

    view |> element("#pipeline-editor-cancel") |> render_click()
    assert_redirect(view, "/monitor")
  end

  test "a dirty editor still asks before a patch away from it", %{conn: conn} = ctx do
    {:ok, view, _html} =
      live(conn, edit_path(ctx.callee, %{"return_to" => edit_path(ctx.caller)}))

    send(view.pid, {:pipeline_editor_dirty, true})
    view |> element("#pipeline-editor-cancel") |> render_click()
    assert has_element?(view, "#pipeline-editor-close-warning")

    view |> element("#pipeline-editor-close-keep") |> render_click()
    assert_patch(view, edit_path(ctx.caller))

    # The question was the callee's: the caller's editor opens without it.
    refute has_element?(view, "#pipeline-editor-close-warning")
    view |> element("#pipeline-editor-cancel") |> render_click()
    assert_patch(view, "/pipelines")
  end
end
