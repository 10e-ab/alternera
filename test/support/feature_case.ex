defmodule AlterneraWeb.FeatureCase do
  @moduledoc """
  Test case for feature tests written with `PhoenixTest`.

  A feature test drives a page the way a user does: it fills a filter by its
  visible label, clicks a button by its text, and reads the rows and the URL
  that result. That is the point — a test that sends `render_change/3` with
  a hand-built payload, or `render_click(view, "sort", ...)` by event name,
  keeps passing when the form stops sending what the handler expects, which
  is how these pages have shipped filter bugs.

  Everything `AlterneraWeb.ConnCase` sets up is kept, including the
  per-test singletons of an `async: true` case. On top of it:

    * the conn carries the endpoint, so `visit/2` needs no `@endpoint`;
    * `PhoenixTest` is imported, with `AlterneraWeb.ListHelpers` for
      reading which rows are shown and `Alternera.ListFixtures` for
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
      use AlterneraWeb.ConnCase, unquote(opts)

      import PhoenixTest
      import Alternera.ListFixtures
      import AlterneraWeb.FeatureCase, only: [assert_url: 3, settle_path: 1]
      import AlterneraWeb.ListHelpers

      setup %{conn: conn} do
        AlterneraWeb.FeatureCase.record_urls()
        {:ok, conn: PhoenixTest.put_endpoint(conn, AlterneraWeb.Endpoint)}
      end
    end
  end

  @doc """
  Sends the test every URL a page it opened handles, for `settle_path/1`.

  A patch message alone can be lost. PhoenixTest looks for one after each
  action with `assert_patch(view, 0)`, and when that finds none it empties
  the mailbox of patches before it raises: one that lands between the two is
  taken, and PhoenixTest reads the raise as "no patch"
  (`MonitorWsMessagesTest`, 2026-12-31). The page's own `handle_params` runs
  for the same patch, and nothing else reads this message.
  """
  def record_urls do
    test = self()
    id = {__MODULE__, test}

    :ok =
      :telemetry.attach(
        id,
        [:phoenix, :live_view, :handle_params, :start],
        &__MODULE__.forward_url/4,
        test
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def forward_url(_event, _measurements, %{uri: uri}, test) do
    # A connected page has the test that opened it as its caller.
    if test in Process.get(:"$callers", []), do: send(test, {__MODULE__, self(), uri})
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

  The URL the page itself last handled (`record_urls/0`) wins over the patch
  messages, which can be lost.
  """
  def settle_path(%PhoenixTest.Live{view: view} = session) do
    _ = :sys.get_state(view.pid)
    Phoenix.LiveViewTest.render(view)

    patched = drain_patches(view, nil)

    case drain_urls(view.pid, nil) || patched do
      nil -> session
      path -> %{session | current_path: path}
    end
  end

  defp drain_urls(pid, last) do
    receive do
      {__MODULE__, ^pid, uri} -> drain_urls(pid, uri)
    after
      0 -> last && relative(URI.parse(last))
    end
  end

  defp relative(%URI{path: path, query: query}) do
    URI.to_string(%URI{path: path || "/", query: query})
  end

  defp drain_patches(view, last) do
    drain_patches(view, Phoenix.LiveViewTest.assert_patch(view, 0))
  rescue
    ArgumentError -> last
  end
end
