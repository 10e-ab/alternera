defmodule AlterneraWeb.Components.ListTabs do
  @moduledoc """
  The entries that switch between sibling list pages that are separate
  LiveViews: Systems, People and Quantum readiness; Alerts, Rules and
  Solved before. They are a `<.side_nav>`, so the sidebar shows them the way
  it shows a page's own sections.

  Each tab is a page: its id is the page's path (with the tenant query when
  the page carries one), and a pick navigates there. The event is handled
  by the `on_mount` hook below, so a page only mounts it:

      on_mount AlterneraWeb.Components.ListTabs

      <:sections title="Systems">
        <.list_tabs id="systems-tabs" active={href(@tenant_query, "/people")}>
          <:tab path={…} label="Systems" icon="hero-server-stack" count={3} />
          <:tab path={…} label="People" icon="hero-users" count={0} />
        </.list_tabs>
      </:sections>
  """
  use Phoenix.Component

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  require Logger

  attr :id, :string, required: true
  attr :active, :string, required: true, doc: "the path of the page on show"
  attr :nav_label, :string, default: "Tabs"

  slot :tab, required: true do
    attr :path, :string, required: true
    attr :label, :string, required: true
    attr :icon, :string, required: true
    attr :count, :any
  end

  def list_tabs(assigns) do
    ~H"""
    <.side_nav id={@id} active={@active} on_select="list_tab" label={@nav_label} numbered>
      <:tab
        :for={tab <- @tab}
        id={tab.path}
        label={tab.label}
        group=""
        icon={tab.icon}
        count={tab[:count]}
      />
    </.side_nav>
    """
  end

  @doc "Handles `list_tab` on the page that mounts it: navigates to the picked page."
  def on_mount(:default, _params, _session, socket),
    do: {:cont, Phoenix.LiveView.attach_hook(socket, :list_tabs, :handle_event, &handle_event/3)}

  defp handle_event("list_tab", %{"tab" => "/" <> _ = path}, socket) do
    if String.starts_with?(path, "//") do
      Logger.warning("ListTabs: refused a tab path that is not on this site: #{inspect(path)}")
      {:halt, socket}
    else
      {:halt, Phoenix.LiveView.push_navigate(socket, to: path)}
    end
  end

  defp handle_event("list_tab", params, socket) do
    Logger.warning("ListTabs: list_tab without a path: #{inspect(params)}")
    {:halt, socket}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}
end
