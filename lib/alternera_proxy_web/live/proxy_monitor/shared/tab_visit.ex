defmodule AlterneraProxyWeb.ProxyMonitor.Shared.TabVisit do
  @moduledoc """
  Re-initialization for stream-backed monitor tabs when the user returns to one.

  The monitor renders exactly one tab component at a time (`:if={@active_tab ==
  ...}`), and every stream tab latches on an `:initialized` assign so it loads
  its rows once, on creation. That relies on LiveView throwing the component's
  state away while it is off screen — which it does **not** do reliably.

  Component state is dropped only after the client acknowledges the removal:
  the server marks the cid, the client answers `cids_will_destroy`, then
  `cids_destroyed`, and a component that is re-rendered before the second leg
  arrives keeps its state on purpose. Two round trips is a long time on a slow
  link, and no time at all in `Phoenix.LiveViewTest`, where the acknowledgement
  is pushed asynchronously and simply loses the race to the next event.

  When it does lose the race the tab comes back with `initialized` still true,
  so it never reloads — and because stream rows live only in the DOM, which was
  patched away, the list renders empty and stays empty until the user changes a
  filter or reloads the page. Assign-backed content does not have this problem:
  the client keeps the component's rendered tree until it acknowledges, so it
  paints again from cache. Streams are the exception, so only stream tabs need
  this.

  The parent counts tab entries in `:tab_visit` and passes the counter down.
  A tab that sees a counter it has not recorded yet clears its latch, which
  puts a surviving component back on the same path as a freshly created one:
  `maybe_initialize/2` rebuilds filters, expansion and rows from the URL.

  Wiring a tab takes two steps:

    1. The parent template passes `tab_visit={@tab_visit}`.
    2. The tab calls `reset_on_revisit/2` in `update/3`, before the
       `:initialized` check.
  """

  import Phoenix.Component, only: [assign: 3]

  @doc """
  Clears the `:initialized` latch when the parent has re-entered this tab.

  A no-op for a component the parent does not pass `:tab_visit` to, and for the
  first visit a component sees — there is nothing to reload on the way in.
  """
  def reset_on_revisit(socket, assigns) do
    case assigns[:tab_visit] do
      nil -> socket
      visit -> apply_visit(socket, visit)
    end
  end

  defp apply_visit(socket, visit) do
    revisited? = socket.assigns.initialized and socket.assigns[:tab_visit] != visit

    socket
    |> assign(:tab_visit, visit)
    |> then(fn socket ->
      if revisited?, do: assign(socket, :initialized, false), else: socket
    end)
  end
end
