defmodule AlterneraWeb.WorkbenchHelpers do
  @moduledoc """
  Opens a thing in the Workbench for a test. The Workbench is a LiveView of
  its own beside the page, so a test of what an editor or a viewer does
  mounts it alone (`live_isolated/3`) and opens the tab the page would ask
  for. Its first pane's elements carry the DOM id prefix `p0-`.

  A page's own test asserts what it asks for instead:
  `assert_push_event(view, "workbench:open", %{item: ^key})`.
  """

  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  alias AlterneraWeb.WorkbenchLive

  # Read by `live_isolated/3`.
  @endpoint AlterneraWeb.Endpoint

  @doc """
  The key of the tab the page `view` asked the Workbench for, the first one
  not taken yet.
  """
  def asked_tab(view) do
    assert_push_event(view, "workbench:open", %{item: key}, 1_000)
    key
  end

  @doc "The Workbench of `conn`'s user with the tab `key` open."
  def open_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  @doc "The Workbench of `conn`'s user with `client`'s tab open; `:new` for a new client."
  def open_client(conn, tenant, :new), do: open_workbench(conn, "client:#{tenant.id}:new")

  def open_client(conn, tenant, client),
    do: open_workbench(conn, "client:#{tenant.id}:#{client.id}")

  @doc """
  Fills in the open client tab, by the names of the form's fields. Each
  section is a form of its own that sends its change at once, so a field is
  looked up by name and changed alone, the sign-in methods first: a method
  that is turned on brings its fields with it.
  """
  def change_client(view, params) do
    {methods, others} =
      Enum.split_with(params, fn {name, _} -> String.starts_with?(name, "method_") end)

    for {name, value} <- methods ++ others do
      if name == "auth_match" do
        view |> element("#p0-client-auth-match-#{value}") |> render_click()
      else
        field = "user[#{name}]" <> if(is_list(value), do: "[]", else: "")

        view
        |> form("#workbench form:has([name='#{field}'])", %{"user" => %{name => value}})
        |> render_change()
      end
    end

    render(view)
  end

  @doc "`change_client/2`, then Save."
  def save_client(view, params) do
    change_client(view, params)
    view |> element("#wb-client-save") |> render_click()
  end

  @doc """
  The test editor at the page address `path` (`/tests/:id/edit`,
  `/tests/new?type=…&from_exchange=…`) as the Workbench tab that address
  opens (`test_run` its execution): `{:ok, view, html}`, as `live/2`.
  `test_layout` and `test_tab` are clicked, as the Workbench keeps them out
  of the tab's key.
  """
  def live_test_editor(conn, path) do
    uri = URI.parse(path)
    params = URI.decode_query(uri.query || "")

    key =
      case String.split(uri.path, "/", trim: true) do
        ["tests", "new"] -> "test:new" <> seed(params)
        ["tests", id, "edit"] -> "test:" <> id <> run(params)
      end

    view = open_workbench(conn, key)

    for {param, control} <- [{"test_layout", "test-layout"}, {"test_tab", "test-tab"}],
        value = params[param],
        do: view |> element("#p0-#{control}-#{value}") |> render_click()

    {:ok, view, render(view)}
  end

  defp run(%{"test_run" => run}), do: "?run=" <> run
  defp run(_params), do: ""

  defp seed(params) do
    case Map.take(params, ["type", "from_exchange"]) do
      seed when seed == %{} -> ""
      seed -> "?" <> URI.encode_query(seed)
    end
  end
end
