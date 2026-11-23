defmodule AlterneraProxy.ResourceFixtures.GadgetScreen do
  @moduledoc "The custom screen of `AlterneraProxy.ResourceFixtures.Gadget` (Resources UI tests)."
  use Phoenix.LiveComponent

  @impl true
  def render(assigns) do
    ~H"""
    <div id="gadget-screen" data-tenant={@tenant_id} data-licensed={to_string(@licensed)}>
      {@resource.label} for {@current_user.email}
    </div>
    """
  end
end
