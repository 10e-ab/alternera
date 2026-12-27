defmodule Alternera.CreateFromExchangeDriver do
  @moduledoc """
  Drives "Create Mock/Spy/Probe" on a recorded exchange the way an operator
  does: the row-menu click opens the test editor in the Workbench on a seeded,
  unsaved test, and saving there is what creates it.

  Neither the monitor's HTTP tab nor Search writes anything, so a test that
  wants "the test this exchange produces" has to follow the operator to the
  editor. That two-step lives here rather than once per suite.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own, unchecked.
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions
  import AlterneraWeb.WorkbenchHelpers, only: [asked_tab: 1, open_workbench: 2]
  # `live/2` expands into a `get/2` on the conn, which comes from ConnTest.
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint AlterneraWeb.Endpoint

  @editor_form "#p0-test-editor-form"

  @doc """
  The tab the monitor's HTTP tab asks for on the row menu's `event` for
  `exchange`.
  """
  @spec ask_in_monitor(Plug.Conn.t(), String.t(), struct()) :: String.t()
  def ask_in_monitor(conn, event, exchange) do
    {:ok, view, _html} = live(conn, "/monitor")

    view |> with_target("#http-tab") |> render_click(event, %{"request_id" => exchange.id})
    asked_tab(view)
  end

  @doc """
  Opens the editor's tab `key` and saves, with `overrides` merged into the form.

  Submitting with no overrides posts the seeded values exactly as the editor
  rendered them, which is the "click through without touching anything" case.
  """
  @spec create_via_editor(Plug.Conn.t(), String.t(), map()) :: String.t()
  def create_via_editor(conn, key, overrides \\ %{}) do
    view = open_workbench(conn, key)
    assert has_element?(view, @editor_form), "the test editor did not open for #{key}"

    html = view |> form(@editor_form, test: overrides) |> render_submit()

    # Every view of one test has the same transport (`transport_pid/1` reads
    # the callers), so a page mounted later would open its tabs in this
    # Workbench instead of asking for them.
    GenServer.stop(view.pid)
    html
  end
end
