defmodule AlterneraWeb.PipelinesLive.FlowSections do
  @moduledoc """
  The flow's sections in the sidebar of its page (`FlowFrame.sections/1`).

  A component, not markup in the page's template: the flow's state changes
  with every draft change and dry run, and a slot of `Layouts.app` would send
  the whole list again each time. This one compares the sections it was given
  with those it has, so only a changed count or reason is sent.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  alias AlterneraWeb.PipelinesLive.FlowFrame

  @impl true
  def update(%{id: id, flow: flow}, socket) do
    {:ok,
     socket
     |> assign(:id, id)
     |> assign(:sections, FlowFrame.sections(flow))
     |> assign(:active, to_string((flow && flow.details_tab) || :configuration))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id <> "-sections"}>
      <.side_nav
        id={@id <> "-mode"}
        active={@active}
        label="Pipeline sections"
        on_select="details_tab"
      >
        <:tab
          :for={section <- @sections}
          id={section.id}
          label={section.label}
          group=""
          icon={section.icon}
          about={section.title}
          disabled={section.disabled}
          pills={section.pills}
        />
      </.side_nav>
    </div>
    """
  end
end
