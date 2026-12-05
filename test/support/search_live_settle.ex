defmodule Alternera.SearchLiveSettle do
  @moduledoc """
  Waits for a Search page to finish its background queries.

  The scan's chunks and the timeline run in tasks linked to the LiveView,
  each holding the test's sandbox connection while it queries. A click that
  navigates away stops the LiveView, which kills a task still in a query;
  the sandbox then closes the connection the test owns, and the test's next
  query fails with an ownership error. Under the load of the async phase a
  query is often still running when the test clicks, so a test that leaves
  the page waits here first.
  """

  import ExUnit.Assertions, only: [assert: 2]
  import Alternera.TestHelpers, only: [assert_eventually: 1]

  @doc "Returns once the Search LiveView behind `view` has no query in flight."
  def await_search_settled(view) do
    assert_eventually(fn ->
      assigns = :sys.get_state(view.pid).socket.assigns

      assert not assigns.search_loading and assigns.timeline_pending_request == nil and
               not assigns.timeline_loading,
             "the search page still has a query in flight"
    end)
  end
end
