defmodule AlterneraProxyWeb.FeatureCase do
  @moduledoc """
  Test case for feature tests written with `PhoenixTest`.

  A feature test drives a page the way a user does: it fills a filter by its
  visible label, clicks a button by its text, and reads the rows and the URL
  that result. That is the point — a test that sends `render_change/3` with
  a hand-built payload, or `render_click(view, "sort", ...)` by event name,
  keeps passing when the form stops sending what the handler expects, which
  is how these pages have shipped filter bugs.

  Everything `AlterneraProxyWeb.ConnCase` sets up is kept, including the
  per-test singletons of an `async: true` case. On top of it:

    * the conn carries the endpoint, so `visit/2` needs no `@endpoint`;
    * `PhoenixTest` is imported, with `AlterneraProxyWeb.ListHelpers` for
      reading which rows are shown and `AlterneraProxy.ListFixtures` for
      creating them.

  Log in with `log_in_user/2` as usual and pass the conn to `visit/2`:

      conn |> log_in_user(user) |> visit("/tests") |> fill_in("Search", with: "orders")

  PhoenixTest acts on the page, not on a `view`. Read rows from the session
  with `visible_row_ids/2`, which accepts it as it accepts a view.

  Assert on the URL with `assert_url/3` rather than PhoenixTest's
  `assert_path/3`. Many of these pages patch the URL from a message a
  component sends its parent, which can land after the action has returned,
  and one action can patch more than once while PhoenixTest records only the
  first. `assert_url/3` waits for both, and for a patch that still lands
  after it has read the others.
  """

  defmacro __using__(opts) do
    quote do
      use AlterneraProxyWeb.ConnCase, unquote(opts)

      import PhoenixTest
      import AlterneraProxy.ListFixtures
      import AlterneraProxyWeb.FeatureCase, only: [assert_url: 3, settle_path: 1]
      import AlterneraProxyWeb.ListHelpers

      setup %{conn: conn} do
        {:ok, conn: PhoenixTest.put_endpoint(conn, AlterneraProxyWeb.Endpoint)}
      end
    end
  end

  @doc """
  Asserts on the session's URL once every patch the last action caused has
  arrived. Takes the same options as `PhoenixTest.assert_path/3`.

  `settle_path/1` reads every patch the view has sent by the time it runs.
  When the URL still does not match, this keeps reading patches until one
  matches or `assert_receive_timeout` runs out, and only then fails. A patch
  sent after the settle has been seen once, under a full parallel run: the
  pools table's second header click showed its rows descending while the
  URL read back `pools_sort_dir=asc` (`MonitorPoolsTest`, 2026-10-03). The
  timeout is an upper bound: a URL that already matches costs nothing.
  """
  def assert_url(session, path, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + assert_receive_timeout()

    session
    |> settle_path()
    |> assert_url_by(path, opts, deadline)
  end

  defp assert_url_by(session, path, opts, deadline) do
    PhoenixTest.assert_path(session, path, opts)
  rescue
    error in ExUnit.AssertionError ->
      case next_patch(session.view, deadline - System.monotonic_time(:millisecond)) do
        nil -> reraise error, __STACKTRACE__
        patched -> assert_url_by(%{session | current_path: patched}, path, opts, deadline)
      end
  end

  # The next patch within `remaining` ms, followed by any already behind it.
  defp next_patch(_view, remaining) when remaining <= 0, do: nil

  defp next_patch(view, remaining) do
    drain_patches(view, Phoenix.LiveViewTest.assert_patch(view, remaining))
  rescue
    ArgumentError -> nil
  end

  defp assert_receive_timeout, do: Keyword.fetch!(ExUnit.configuration(), :assert_receive_timeout)

  @doc """
  Moves the session's path to the last patch the view has sent.

  Two things make the recorded path lag behind the page:

    * PhoenixTest reads one patch per action (`assert_patch(view, 0)`), the
      first. When one action patches twice — a label click on the tests list
      republishes the expanded rows and then the label filter, each with
      `replace: true` — the browser ends on the second URL, and the session
      reports the first.
    * A component that asks its parent to patch does it with `send/2`, so the
      patch can happen after the action has returned. `render/1` does not
      help with that: it reads the test proxy's last state and never enters
      the view process, so on a loaded CI runner it could run before the view
      had handled the message, and the zero-timeout read below found no
      patch (`AdminTenantsTest`, 2026-09-26). A call into the view process is
      served only after every message already in its mailbox, and the patch
      that message produced reaches the proxy before the proxy serves the
      render that follows, so after both the patch is there to read.
  """
  def settle_path(%PhoenixTest.Live{view: view} = session) do
    _ = :sys.get_state(view.pid)
    Phoenix.LiveViewTest.render(view)

    case drain_patches(view, nil) do
      nil -> session
      path -> %{session | current_path: path}
    end
  end

  defp drain_patches(view, last) do
    drain_patches(view, Phoenix.LiveViewTest.assert_patch(view, 0))
  rescue
    ArgumentError -> last
  end
end
