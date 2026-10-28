defmodule AlterneraProxyWeb.ProxyMonitor.TabVisitTest do
  @moduledoc """
  A stream tab that survives a trip to another tab has to reload.

  LiveView drops a hidden component's state only once the client acknowledges
  the removal, two round trips later, so a component can come back with its
  state — and its `:initialized` latch — intact while the DOM holding its
  stream rows is gone. Without the reload the list renders empty and stays
  empty. See `AlterneraProxyWeb.ProxyMonitor.Shared.TabVisit`.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ProxyMonitor.Shared.TabVisit
  alias Phoenix.LiveView.Socket

  defp socket(assigns) do
    %Socket{assigns: Map.put(assigns, :__changed__, %{})}
  end

  test "a component that has not seen a counter yet only records it" do
    result = TabVisit.reset_on_revisit(socket(%{initialized: false}), %{tab_visit: 3})

    assert result.assigns.tab_visit == 3
    refute result.assigns.initialized
  end

  test "an unchanged counter leaves an initialized tab alone" do
    result =
      TabVisit.reset_on_revisit(socket(%{initialized: true, tab_visit: 3}), %{tab_visit: 3})

    assert result.assigns.initialized,
           "re-rendering the visible tab must not throw its loaded rows away"
  end

  test "a bumped counter clears the latch so the tab reloads" do
    result =
      TabVisit.reset_on_revisit(socket(%{initialized: true, tab_visit: 3}), %{tab_visit: 4})

    refute result.assigns.initialized,
           "a component that outlived the tab switch still lost its stream DOM"

    assert result.assigns.tab_visit == 4
  end

  test "a partial send_update carrying no counter changes nothing" do
    result =
      TabVisit.reset_on_revisit(socket(%{initialized: true, tab_visit: 3}), %{other: :assign})

    assert result.assigns.initialized
    assert result.assigns.tab_visit == 3
  end
end
