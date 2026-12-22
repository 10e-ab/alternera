defmodule AlterneraWeb.Components.ListTabs do
  @moduledoc """
  The tab strip that switches between sibling list pages that are separate
  LiveViews: Systems, People and Quantum readiness; Requests and Tasks;
  Alerts, Rules and Solved before. It is the white strip Pipelines draws
  around its `<.alternera_tabs>`, so the switch looks the same from each
  page and the same as a page's own tabs.

  Each tab is a page: its id is the page's path (with the tenant query when
  the page carries one), and a pick navigates there. The event is handled
  by the `on_mount` hook below, so a page only mounts it:

      on_mount AlterneraWeb.Components.ListTabs

      <.list_tabs id="systems-tabs" active={href(@tenant_query, "/people")}>
        <:tab path={href(@tenant_query, "/systems")} label="Systems" count={3} />
        <:tab path={href(@tenant_query, "/people")} label="People" count={0} />
      </.list_tabs>
  """
  use Phoenix.Component

  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_tabs: 1]

  require Logger

  attr :id, :string, required: true
  attr :active, :string, required: true, doc: "the path of the page on show"
  attr :nav_label, :string, default: "Tabs"

  slot :tab, required: true do
    attr :path, :string, required: true
    attr :label, :string, required: true
    attr :count, :any
  end

  def list_tabs(assigns) do
    ~H"""
    <div
      data-palette-section="Navigation"
      class="bg-white dark:bg-gray-800 shadow-sm rounded-lg mb-6 px-6"
    >
      <.alternera_tabs
        id={@id}
        active={@active}
        on_change="list_tab"
        nav_label={@nav_label}
        class="border-none mb-0"
      >
        <:tab :for={tab <- @tab} id={tab.path} label={tab.label} count={tab[:count]} />
      </.alternera_tabs>
    </div>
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
