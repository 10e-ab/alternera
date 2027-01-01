defmodule Alternera.OfflineGuardPage do
  @moduledoc """
  A page for `AlterneraWeb.OfflineGuardTest`: each event, message and update
  does what the test hands it as a function.
  """
  use Boundary, top_level?: true, check: [in: false, out: false]
  use AlterneraWeb, :live_view

  @palette_events ~w[typed]
  use AlterneraWeb.PaletteAction

  on_mount {AlterneraWeb.OfflineGuard, :default}

  @impl true
  def mount(_params, %{"test" => test} = session, socket) do
    fail(session["mount"])
    send(test, {:mounted, self()})
    {:ok, assign(socket, test: test, text: "", done: 0, given: fn -> :given end)}
  end

  defp fail(nil), do: :ok
  defp fail("bug"), do: raise("a bug")

  defp fail("gone") do
    raise Ash.Error.to_ash_error(%DBConnection.ConnectionError{message: "connection refused"})
  end

  @impl true
  def handle_event("typed", %{"text" => text}, socket),
    do: {:noreply, assign(socket, :text, text)}

  @impl true
  def handle_info({:do, run}, socket) do
    run.()
    send(socket.assigns.test, :done)
    {:noreply, update(socket, :done, &(&1 + 1))}
  end

  def handle_info({:give, run}, socket), do: {:noreply, assign(socket, :given, run)}

  def handle_info({:await, run}, socket), do: {:noreply, start_async(socket, :run, run)}

  @impl true
  def handle_async(:run, {:ok, run}, socket) do
    run.()
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="guarded">
      <form id="typed" phx-change="typed"><input name="text" value={@text} /></form>
      <span id="done">{@done}</span>
      <.live_component module={Alternera.OfflineGuardPart} id="part" given={@given} />
    </div>
    """
  end
end
