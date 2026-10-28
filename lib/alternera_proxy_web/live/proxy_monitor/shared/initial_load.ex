defmodule AlterneraProxyWeb.ProxyMonitor.Shared.InitialLoad do
  @moduledoc """
  Reads a monitor tab's first page once, after the connected mount's first
  render, rather than on both renders.

  LiveView renders a page twice, for the HTML response and again when the
  socket connects, and the two share nothing, so a tab that read its rows in
  `update/2` read them twice. With this the dead render reads nothing and the
  tab shows its loading state; the connected mount sends the component an
  `initial_load` update and returns, so its first reply goes out without
  waiting for the query, and the rows follow in the next one.

  The read stays in the component's process (the LiveView's): live rows that
  arrive after it are applied after it, in order, so nothing has to be held
  back. The HTTP tab reads its first page in a task instead and holds the
  live rows meanwhile (`HttpTab.start_initial_load/1`).

  Wiring a tab takes three steps:

    1. `start/2` where `maybe_initialize/2` used to load, with whatever the
       load needs (a page number, or nil).
    2. A first `update/2` clause for `%{initial_load: true}` that calls
       `take/1` and loads on `{:load, arg, socket}`, and `forget/1` at the
       top of the tab's load.
    3. The table's `empty_message` reads "Loading ..." while `@loading`.
  """

  import Phoenix.Component, only: [assign: 3]

  @doc """
  Marks the first read as due and, on the connected mount, asks for it.
  `arg` is handed back by `take/1`.
  """
  def start(socket, arg \\ nil) do
    if Phoenix.LiveView.connected?(socket),
      do: Phoenix.LiveView.send_update(socket.assigns.myself, %{initial_load: true})

    socket
    |> assign(:initial_load, {:pending, arg})
    |> assign(:loading, true)
  end

  @doc """
  `{:load, arg, socket}` when the first read is still due, `{:skip, socket}`
  once it has been taken or a load has answered the tab (`forget/1`).
  """
  def take(%{assigns: %{initial_load: {:pending, arg}}} = socket),
    do: {:load, arg, forget(socket)}

  def take(socket), do: {:skip, socket}

  @doc """
  Drops a first read still due. The tab's own load calls it, so a filter or
  range change that lands before the first read answers the tab alone.
  """
  def forget(socket), do: assign(socket, :initial_load, nil)
end
