defmodule Alternera.ResourceFixtures.GadgetScreen do
  @moduledoc "The custom screen of `Alternera.ResourceFixtures.Gadget` (Resources UI tests)."
  use Alternera.Resource.UI, :surface

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} data-tenant={@ctx.tenant_id} data-available={to_string(@ctx.available?)}>
      <span id={@prefix <> "label"}>{@ctx.resource.label}</span>
      <span id={@prefix <> "tab"}>{@params["tab"] || "all"}</span>
    </div>
    """
  end
end
