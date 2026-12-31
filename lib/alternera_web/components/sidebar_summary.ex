defmodule AlterneraWeb.Components.SidebarSummary do
  @moduledoc """
  What the thing a page shows is, in short, under its sections in the sidebar
  (`Layouts.app`'s `:sections`, after the `<.side_nav>`): a pipeline's
  settings and what is around it (`PipelinesLive.FlowSummary`), a
  simulation's plan and its runs (`Tests.SimulationFrame`).

  While the sidebar is a strip of icons there is no room for it, so a button
  of the strip opens it beside the sidebar, over the page. Escape, a click
  elsewhere, and what closes it by `close/1` fold it away again; all of it is
  the browser's.

  Ids: `<id>`, its button `<id>-peek`, its content `<id>-panel`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS

  attr :id, :string, required: true
  attr :title, :string, default: "Summary"
  attr :icon, :string, default: "hero-information-circle"
  slot :inner_block, required: true

  def sidebar_summary(assigns) do
    ~H"""
    <div
      id={@id}
      class="alternera-summary"
      phx-click-away={close(@id)}
      phx-window-keydown={close(@id)}
      phx-key="Escape"
      data-palette-section={@title}
    >
      <button
        type="button"
        id={"#{@id}-peek"}
        class="alternera-sidebar-link alternera-summary-peek w-full"
        phx-click={toggle(@id)}
        aria-expanded="false"
        aria-controls={"#{@id}-panel"}
        title={@title}
        aria-label={@title}
      >
        <.icon name={@icon} class="w-[18px] h-[18px] shrink-0" />
      </button>
      <div id={"#{@id}-panel"} class="alternera-summary-panel">
        <h2 class="alternera-summary-title">{@title}</h2>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  defp toggle(id),
    do:
      JS.toggle_attribute({"data-peek", "true"}, to: "##{id}-panel")
      |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{id}-peek")

  @doc "Folds the Summary `id` away where it is open over the page."
  @spec close(String.t()) :: JS.t()
  def close(id),
    do:
      JS.remove_attribute("data-peek", to: "##{id}-panel")
      |> JS.set_attribute({"aria-expanded", "false"}, to: "##{id}-peek")
end
