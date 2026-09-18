defmodule ReactiveProxyWeb.TenantShow.VariablesTabForbiddenTest do
  @moduledoc """
  A refused variable save rendered the Ash error struct through `inspect` in
  the dialog. Rendered in an isolated host for a `log_viewer` member, so the
  resource's role policy refuses the create. (An unlicensed feature no longer
  gets this far: the tab is delete-only then and refuses before the resource
  is asked — see variables_delete_only_test.exs.)
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  defmodule HostLive do
    @moduledoc false
    use ReactiveProxyWeb, :live_view

    alias ReactiveProxyWeb.TenantShow.VariablesTab

    @impl true
    def mount(_params, %{"tenant" => tenant, "user" => user}, socket) do
      {:ok, assign(socket, tenant: tenant, current_user: user)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={VariablesTab}
        id="variables-tab"
        tenant={@tenant}
        current_user={@current_user}
      />
      """
    end
  end

  test "a refused save reads as a sentence" do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    viewer =
      create_user(%{
        email: "var-forbidden-viewer-#{unique_id}@test.com",
        name: "Var Forbidden Viewer #{unique_id}"
      })

    create_membership(viewer, tenant, "log_viewer")

    ReactiveProxy.Licensing.put_test_override(:features, %{variables: true})

    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive, session: %{"tenant" => tenant, "user" => viewer})

    view
    |> element("button[phx-click='show_create_variable_modal']", "New Variable")
    |> render_click()

    view
    |> form("#variable-form", %{
      "variable_form" => %{"key" => "DENIED", "value" => "v", "is_global" => "true"}
    })
    |> render_submit()

    html = render(view)
    assert html =~ "You don&#39;t have permission to perform this action"
    refute html =~ "%Ash.Error"
  end
end
