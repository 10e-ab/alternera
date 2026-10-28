defmodule AlterneraProxyWeb.Live.Hooks.AssistantHookModalTest do
  @moduledoc """
  The open viewer modal reaches the assistant's page context from the URL
  (spec 066, FR-020): `AssistantHook`'s `:handle_params` hook reads it
  through `AlterneraProxyWeb.ViewerModals` as the URL changes, and
  `page_context/1` names it at send time.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxyWeb.Live.Hooks.AssistantHook

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})

    # A trace of two, so the monitor's trace modal opens on it rather than
    # refusing the parameter and taking it out of the URL.
    root = create_http_exchange(tenant, %{url: "https://trace.example.test/root"})

    child =
      create_http_exchange(tenant, %{
        url: "https://trace.example.test/child",
        parent_exchange_id: root.id,
        trace_id: root.id
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, child: child}
  end

  defp context(view), do: AssistantHook.page_context(:sys.get_state(view.pid).socket)

  test "the monitor names the trace modal its URL opens", %{conn: conn, child: child} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&trace=#{child.id}")
    render_async(view, 5_000)

    assert has_element?(view, "#trace-modal")
    assert %{page: :monitor, modal: :trace, modal_id: modal_id} = context(view)
    assert modal_id == child.id
  end

  test "the context carries the URL path without its query string", %{conn: conn, child: child} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&trace=#{child.id}")
    render_async(view, 5_000)

    assert %{path: "/monitor"} = context(view)
  end

  test "a patch without the parameter forgets the modal", %{conn: conn, child: child} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&trace=#{child.id}")
    render_async(view, 5_000)
    render_patch(view, "/monitor?monitor_tab=http")

    assert %{modal: nil, modal_id: nil} = context(view)
  end

  test "a value the modal refuses leaves the context with the URL", %{conn: conn} do
    # The refusal's warning is captured rather than printed.
    ExUnit.CaptureLog.capture_log(fn ->
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&trace=#{Uniq.UUID.uuid7()}")
      render_async(view, 5_000)
      _ = render(view)

      assert %{modal: nil, modal_id: nil} = context(view)
    end)
  end

  test "the test version history names its test from the path", %{conn: conn, tenant: tenant} do
    test =
      AlterneraProxy.Testing.Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "History Mock",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, view, _html} = live(conn, "/tests/#{test.id}/history")
    render_async(view, 5_000)

    assert %{modal: :test_history, modal_id: modal_id} = context(view)
    assert modal_id == test.id
  end

  test "a parameter of another page's modal is not a modal here", %{conn: conn, child: child} do
    {:ok, view, _html} = live(conn, "/search?search_type=http&trace=#{child.id}")
    render_async(view, 5_000)

    assert %{page: :search, modal: nil, modal_id: nil} = context(view)
  end
end
