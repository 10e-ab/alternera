defmodule Alternera.OfflineGuardPart do
  @moduledoc "The component of `Alternera.OfflineGuardPage`."
  use Boundary, top_level?: true, check: [in: false, out: false]
  use AlterneraWeb, :live_component

  @impl true
  def update(assigns, socket) do
    {:ok, assign(socket, said: assigns.given.(), run: assigns.given)}
  end

  @impl true
  def handle_event("run", _params, socket) do
    {:noreply, assign(socket, :said, socket.assigns.run.())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="guarded-part">
      <button id="run" phx-click="run" phx-target={@myself}>{inspect(@said)}</button>
    </div>
    """
  end
end
