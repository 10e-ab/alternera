defmodule AlterneraProxy.CreateFromExchangeDriver do
  @moduledoc """
  Drives "Create Mock/Spy/Probe" on a recorded exchange the way an operator
  does: the row-menu click navigates to the test editor on a seeded, unsaved
  test, and saving there is what creates it.

  Neither the monitor's HTTP tab nor Search writes anything any more, so a test
  that wants "the test this exchange produces" has to follow the operator to
  the editor. That two-step lives here rather than once per suite.
  """

  import ExUnit.Assertions
  # `live/2` expands into a `get/2` on the conn, which comes from ConnTest.
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint AlterneraProxyWeb.Endpoint

  @editor_form "#test-editor-form"

  @doc """
  The editor path a surface navigated to, from what its click returned.

  Accepts either a LiveView `render_click/3` result or the `{:noreply, socket}`
  a LiveComponent handler returns, so both surfaces can be driven the way they
  actually are.
  """
  @spec editor_path(term()) :: String.t()
  def editor_path({:error, {:live_redirect, %{to: to}}}), do: to
  def editor_path({:noreply, socket}), do: editor_path(socket)

  def editor_path(%Phoenix.LiveView.Socket{redirected: {:live, :redirect, %{to: to}}}), do: to

  def editor_path(other) do
    flunk("expected a live redirect to the test editor, got: #{inspect(other)}")
  end

  @doc """
  Opens the editor at `path` and saves, with `overrides` merged into the form.

  Submitting with no overrides posts the seeded values exactly as the editor
  rendered them, which is the "click through without touching anything" case.
  """
  @spec create_via_editor(Plug.Conn.t(), String.t(), map()) :: String.t()
  def create_via_editor(conn, path, overrides \\ %{}) do
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, @editor_form), "the test editor did not open at #{path}"

    view |> form(@editor_form, test: overrides) |> render_submit()
  end

  @doc "The editor form's selector, for suites that drive it directly."
  @spec editor_form() :: String.t()
  def editor_form, do: @editor_form
end
