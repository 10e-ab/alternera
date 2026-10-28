defmodule AlterneraProxyWeb.TestsLive.EditorPatchNavigationTest do
  @moduledoc """
  Two tests' editors are both `TestsLive`'s: the modal stack's strip
  patches between them (`data-stack-patch`), a close back to the editor it
  opened from patches, and the editor left behind leaves its editing
  session (`Live.Shared.ModalEditorNav`).
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test patch #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    [one, two] = for name <- ["One", "Two"], do: create_mock(tenant, name)

    on_exit(fn ->
      for mock <- [one, two],
          pid = Sessions.lookup(Sessions.key(tenant.id, :test, mock.id)),
          do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, one: one, two: two}
  end

  defp create_mock(tenant, name) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "#{name} #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      host_pattern: "#{String.downcase(name)}.example.com",
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp clients(tenant, test) do
    case Sessions.lookup(Sessions.key(tenant.id, :test, test.id)) do
      nil -> []
      pid -> Session.snapshot(pid).clients
    end
  end

  defp stack_key(view, test),
    do: has_element?(view, "#test-editor-modal-stack[data-stack-key='test:#{test.id}']")

  test "a patch from one test's editor to another's swaps the editor and its session",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/tests/#{ctx.one.id}/edit")
    _ = render(view)
    assert [_] = clients(ctx.tenant, ctx.one)

    assert has_element?(
             view,
             "#test-editor-modal-stack[data-stack-patch~='/tests/:id/edit']"
           )

    refute has_element?(
             view,
             "#test-editor-modal-stack[data-stack-patch~='/tests/:id/response-body']"
           )

    return_to = "/tests/#{ctx.one.id}/edit"
    render_patch(view, "/tests/#{ctx.two.id}/edit?" <> URI.encode_query(%{return_to: return_to}))

    assert stack_key(view, ctx.two)
    assert has_element?(view, "#test-editor-component-#{ctx.two.id} > #test-editor")
    refute has_element?(view, "#test-editor-component-#{ctx.one.id}")
    _ = render(view)
    assert clients(ctx.tenant, ctx.one) == []
    assert [_] = clients(ctx.tenant, ctx.two)

    # Close comes back to the first editor without leaving the page.
    view |> element("#test-editor-cancel") |> render_click()
    assert_patch(view, return_to)

    assert stack_key(view, ctx.one)
    _ = render(view)
    assert clients(ctx.tenant, ctx.two) == []
    assert [_] = clients(ctx.tenant, ctx.one)
  end
end
