defmodule AlterneraProxyWeb.TestsLive.ExecutionEditPatchTest do
  @moduledoc """
  The execution modal and the test editor are both `TestsLive`'s: Edit Test
  in Execution Details, and Edit Test on an Executions tab row, are live
  patches to the editor, and the editor's Close patches back to where it
  was opened, the execution modal open again (`ModalEditorNav.editor_path/4`).
  The failure review keeps its navigation.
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
  alias AlterneraProxy.Testing.TestExecution

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Execution edit #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    mock = create_mock(tenant)

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :test, mock.id)),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, mock: mock}
  end

  defp create_mock(tenant) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      host_pattern: "mock.example.com",
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_execution(tenant, test, result) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: :mock,
        execution_result: result,
        match_type: :conditions
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp clients(tenant, test) do
    case Sessions.lookup(Sessions.key(tenant.id, :test, test.id)) do
      nil -> []
      pid -> Session.snapshot(pid).clients
    end
  end

  defp query(path), do: URI.decode_query(URI.parse(path).query || "")

  defp execution_modal?(view, execution),
    do:
      has_element?(
        view,
        "#test-execution-details-modal-stack[data-stack-key='test-execution:#{execution.id}']"
      )

  defp editor?(view, test),
    do: has_element?(view, "#test-editor-component-#{test.id} > #test-editor")

  test "Edit Test in Execution Details patches to the editor, and Close patches back",
       %{conn: conn} = ctx do
    execution = record_execution(ctx.tenant, ctx.mock, :success)
    page = "/tests?execution_id=#{execution.id}&tests_tab=mocks_spies"

    {:ok, view, _html} = live(conn, page)
    _ = render(view)
    assert execution_modal?(view, execution)

    # Opened from the list: the stack's base is the hook's default, this
    # page without `execution_id`.
    refute has_element?(view, "#test-execution-details-modal-stack[data-stack-base]")

    # The strip can patch to the editor: it is this LiveView's route.
    assert has_element?(
             view,
             "#test-execution-details-modal-stack[data-stack-patch~='/tests/:id/edit']"
           )

    link = "#test-execution-edit-test"
    assert has_element?(view, "#{link}[data-phx-link='patch'][data-return-to-current]")

    view |> element(link) |> render_click()
    editor_url = assert_patch(view)

    assert URI.parse(editor_url).path == "/tests/#{ctx.mock.id}/edit"
    params = query(editor_url)
    # The page's own params stay behind the editor; the modal's leave.
    assert params["tests_tab"] == "mocks_spies"
    refute Map.has_key?(params, "execution_id")
    assert query(params["return_to"])["execution_id"] == execution.id

    assert editor?(view, ctx.mock)
    refute execution_modal?(view, execution)
    _ = render(view)
    assert [_] = clients(ctx.tenant, ctx.mock)

    view |> element("#test-editor-cancel") |> render_click()
    back = assert_patch(view)

    assert URI.parse(back).path == "/tests"
    assert query(back)["execution_id"] == execution.id
    assert execution_modal?(view, execution)
    refute has_element?(view, "#test-editor-component-#{ctx.mock.id}")
    _ = render(view)
    assert clients(ctx.tenant, ctx.mock) == []
  end

  test "an execution opened from the monitor keeps its return_to through the editor",
       %{conn: conn} = ctx do
    execution = record_execution(ctx.tenant, ctx.mock, :success)
    monitor = "/monitor?monitor_tab=http"

    {:ok, view, _html} =
      live(
        conn,
        "/tests?" <> URI.encode_query(%{"execution_id" => execution.id, "return_to" => monitor})
      )

    _ = render(view)

    # The stack it starts closes back to the monitor, not to the Tests page:
    # the `ModalStack` hook goes to the base once the last modal has closed
    # on another page than the base's.
    assert has_element?(
             view,
             ~s{#test-execution-details-modal-stack[data-stack-base="#{monitor}"]}
           )

    view |> element("#test-execution-edit-test") |> render_click()
    editor_url = assert_patch(view)

    editor_return = query(editor_url)["return_to"]
    assert query(editor_return)["return_to"] == monitor

    view |> element("#test-editor-cancel") |> render_click()
    back = assert_patch(view)
    assert query(back) == query(editor_return)
    assert execution_modal?(view, execution)

    # The execution modal's Close still goes back to the monitor.
    view
    |> element(~s{button[phx-click="close_execution_details"]:not([id$="-close-x"])})
    |> render_click()

    assert_redirect(view, monitor)
  end

  test "Edit Test in the failure review still navigates", %{conn: conn} = ctx do
    _execution = record_execution(ctx.tenant, ctx.mock, :failure)

    {:ok, view, _html} = live(conn, "/tests")
    view |> element("button[phx-click=review_failures]") |> render_click()

    refute has_element?(view, "#test-execution-edit-test")

    view
    |> element("#test-execution-details-modal button[phx-click=edit_test]")
    |> render_click()

    {path, _flash} = assert_redirect(view)
    assert URI.parse(path).path == "/tests/#{ctx.mock.id}/edit"
  end

  test "Edit Test on an Executions tab row patches, and Close comes back to the tab",
       %{conn: conn} = ctx do
    execution = record_execution(ctx.tenant, ctx.mock, :success)

    {:ok, view, _html} = live(conn, "/tests?tests_tab=executions")
    _ = render(view)

    # The row's details hold the link.
    view
    |> element("#test-executions-table [data-row-id='#{execution.id}'] .main-row-content")
    |> render_click()

    # The expansion patches the URL too.
    _ = assert_patch(view)

    link = "#execution-edit-test-#{execution.id}"
    assert has_element?(view, "#{link}[data-phx-link='patch'][data-return-to-current]")

    view |> element(link) |> render_click()
    editor_url = assert_patch(view)

    assert URI.parse(editor_url).path == "/tests/#{ctx.mock.id}/edit"
    assert query(editor_url)["tests_tab"] == "executions"
    assert query(query(editor_url)["return_to"])["tests_tab"] == "executions"
    assert editor?(view, ctx.mock)

    view |> element("#test-editor-cancel") |> render_click()
    back = assert_patch(view)
    assert URI.parse(back).path == "/tests"
    assert query(back)["tests_tab"] == "executions"
    refute has_element?(view, "#test-editor-component-#{ctx.mock.id}")
  end
end
