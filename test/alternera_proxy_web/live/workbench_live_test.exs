defmodule AlterneraProxyWeb.WorkbenchLiveTest do
  @moduledoc """
  The Workbench (a spike, `docs/WORKBENCH_DESIGN.md`) in isolation: its
  tabs (open, select, close, Close all, minimise), the tenant it follows,
  the tabs a reload hands back, the trace as its item, and
  `AlterneraProxyWeb.Workbench.open/2` through the registry.

  The hook's part (the click listener, sessionStorage) is the browser's;
  here its events are pushed with `render_hook/3`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    # What does not open is logged at warning and info level.
    raise_module_level(WorkbenchLive, :info)
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Workbench User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    root = create_http_exchange(tenant, %{url: "https://wb.example.test/root"})

    child =
      create_http_exchange(tenant, %{
        url: "https://wb.example.test/child",
        parent_exchange_id: root.id,
        trace_id: root.id
      })

    grandchild =
      create_http_exchange(tenant, %{
        url: "https://wb.example.test/grandchild",
        parent_exchange_id: child.id,
        trace_id: root.id
      })

    alone = create_http_exchange(tenant, %{url: "https://wb.example.test/alone"})

    {:ok,
     conn: log_in_user(conn, user),
     user: user,
     tenant: tenant,
     root: root,
     child: child,
     grandchild: grandchild,
     alone: alone}
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    view
  end

  defp key(exchange), do: "trace:#{exchange.id}"

  defp open(view, exchange), do: render_hook(view, "open", %{"item" => key(exchange)})

  # The keys of the tabs in order, and the selected one.
  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp selected_key(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-selected='true']")
    |> LazyHTML.attribute("data-workbench-tab")
    |> List.first()
  end

  defp close_tab(view, index),
    do: view |> element("#workbench-tab-#{index}-close") |> render_click()

  defp select_tab(view, index),
    do: view |> element("#workbench-tab-#{index}-select") |> render_click()

  describe "with no tabs" do
    test "renders the hook's element and nothing visible", %{conn: conn} do
      view = mount_workbench(conn)

      assert has_element?(view, "#workbench[phx-hook='Workbench']")
      refute has_element?(view, "#workbench-modal")
      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")
    end

    test "renders nothing at all with the feature off", %{conn: conn} do
      set_feature_flag(:workbench_enabled, false)
      view = mount_workbench(conn)

      assert has_element?(view, "#workbench-off")
      refute has_element?(view, "#workbench")
    end
  end

  describe "opening" do
    test "a new item opens a tab, selected, with its trace", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      assert has_element?(view, "#workbench-modal")
      assert tab_keys(view) == [key(ctx.root)]
      assert selected_key(view) == key(ctx.root)
      assert has_element?(view, "#workbench-tab-0-select", "Trace ·")

      for exchange <- [ctx.root, ctx.child, ctx.grandchild] do
        assert has_element?(view, "#p0-trace-modal-member-#{exchange.id}")
      end

      assert_push_event(view, "workbench:persist", %{
        items: [%{key: _key, tenant_id: tenant_id}],
        minimised: false
      })

      assert tenant_id == ctx.tenant.id
    end

    test "an open item is selected where it is", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)
      open(view, ctx.root)

      assert tab_keys(view) == [key(ctx.root), key(ctx.child)]
      assert selected_key(view) == key(ctx.root)
    end

    # The client takes two components under one DOM id for one element and
    # keeps the first tab's body after a switch; each tab has its own.
    test "each tab's item renders under its own DOM id", %{conn: conn} = ctx do
      other_root = create_http_exchange(ctx.tenant, %{url: "https://wb.example.test/other"})

      other =
        create_http_exchange(ctx.tenant, %{
          url: "https://wb.example.test/other-child",
          parent_exchange_id: other_root.id,
          trace_id: other_root.id
        })

      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, other)

      root_item = "#" <> Workbench.item_dom_id(key(ctx.root))
      other_item = "#" <> Workbench.item_dom_id(key(other))
      assert root_item != other_item
      assert has_element?(view, other_item)
      refute has_element?(view, root_item)

      select_tab(view, 0)
      assert has_element?(view, root_item)
      refute has_element?(view, other_item)
    end

    test "a new item goes in after the selected tab", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)
      select_tab(view, 0)
      open(view, ctx.grandchild)

      assert tab_keys(view) == [key(ctx.root), key(ctx.grandchild), key(ctx.child)]
      assert selected_key(view) == key(ctx.grandchild)
    end

    test "an item that does not open is logged and opens nothing", %{conn: conn} = ctx do
      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          open(view, ctx.alone)
          render_hook(view, "open", %{"item" => "trace:not-a-uuid"})
          render_hook(view, "open", %{"item" => "nothing:#{ctx.root.id}"})
        end)

      assert log =~ "alone in its trace"
      assert log =~ "not a Workbench item"
      refute has_element?(view, "#workbench-modal")
    end

    test "opening restores a minimised Workbench", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      view |> element("#workbench-minimise") |> render_click()
      open(view, ctx.child)

      assert has_element?(view, "#workbench-modal")
      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")
    end
  end

  describe "closing" do
    setup %{conn: conn} = ctx do
      view = mount_workbench(conn)
      for exchange <- [ctx.root, ctx.child, ctx.grandchild], do: open(view, exchange)
      %{view: view}
    end

    test "closing the selected tab selects the one to its right", %{view: view} = ctx do
      select_tab(view, 1)
      close_tab(view, 1)

      assert tab_keys(view) == [key(ctx.root), key(ctx.grandchild)]
      assert selected_key(view) == key(ctx.grandchild)
    end

    test "closing the last tab on the right selects the one to its left", %{view: view} = ctx do
      close_tab(view, 2)

      assert tab_keys(view) == [key(ctx.root), key(ctx.child)]
      assert selected_key(view) == key(ctx.child)
    end

    test "closing another tab keeps the selection", %{view: view} = ctx do
      close_tab(view, 0)
      assert selected_key(view) == key(ctx.grandchild)
    end

    test "Close closes the selected tab", %{view: view} = ctx do
      view |> element("#workbench-close") |> render_click()
      assert selected_key(view) == key(ctx.child)
      assert tab_keys(view) == [key(ctx.root), key(ctx.child)]
    end

    test "closing the last one closes the Workbench", %{view: view} do
      close_tab(view, 0)
      close_tab(view, 0)
      close_tab(view, 0)

      refute has_element?(view, "#workbench-modal")
      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")
      assert_push_event(view, "workbench:persist", %{items: []})
    end

    test "Close all closes everything", %{view: view} do
      view |> element("#workbench-close-all") |> render_click()

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench")
    end
  end

  describe "minimising" do
    test "hides the frame behind a pill with the count, and restores", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)

      view |> element("#workbench-minimise") |> render_click()

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "Workbench · 2")
      assert_push_event(view, "workbench:persist", %{minimised: true})

      render_click(view, "restore", %{})

      assert has_element?(view, "#workbench-modal")
      assert tab_keys(view) == [key(ctx.root), key(ctx.child)]
      assert selected_key(view) == key(ctx.child)
    end

    test "Escape and the frame's × minimise, keeping every tab", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)

      view |> element("#workbench-modal") |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "Workbench · 2")

      render_click(view, "restore", %{})

      view
      |> element("#workbench-modal-close-x[aria-label='Minimise Workbench']")
      |> render_click()

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "Workbench · 2")
    end

    test "the backdrop does nothing", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      refute has_element?(view, "#workbench-modal-backdrop[phx-click]")
    end
  end

  # A lone tab's frame is centred; from the second tab on it is pinned (the
  # hook keeps its corner, app.css moves it) until the Workbench is empty.
  describe "pinning the frame" do
    defp pinned?(view) do
      has_element?(view, "#workbench[data-pinned='true']") and
        has_element?(view, "#workbench-modal-row[data-modal-pinned]")
    end

    defp unpinned?(view) do
      has_element?(view, "#workbench[data-pinned='false']") and
        not has_element?(view, "#workbench-modal-row[data-modal-pinned]")
    end

    test "a lone tab is centred, a second one pins", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      assert has_element?(view, "#workbench-modal")
      assert unpinned?(view)
      assert_push_event(view, "workbench:persist", %{pinned: false})

      open(view, ctx.child)

      assert pinned?(view)
      assert_push_event(view, "workbench:persist", %{pinned: true})
      # Viewers only: the frame stays at the first one's corner.
      assert has_element?(view, "#workbench[data-pin-at-top='false']")
    end

    test "switching, closing down to one and minimising keep it pinned", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)

      select_tab(view, 0)
      assert pinned?(view)

      close_tab(view, 1)
      assert tab_keys(view) == [key(ctx.root)]
      assert pinned?(view)

      view |> element("#workbench-minimise") |> render_click()
      assert has_element?(view, "#workbench[data-pinned='true']")
      render_click(view, "restore", %{})
      assert pinned?(view)
    end

    test "Close all releases it, and the next lone tab is centred", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)

      view |> element("#workbench-close-all") |> render_click()
      assert has_element?(view, "#workbench[data-pinned='false']")

      open(view, ctx.grandchild)
      assert unpinned?(view)
    end

    test "closing the last tab releases it", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)
      close_tab(view, 0)
      close_tab(view, 0)

      open(view, ctx.root)
      assert unpinned?(view)
    end

    test "a reload brings it back pinned when it was, or with two or more tabs",
         %{conn: conn} = ctx do
      reload = fn items, pinned ->
        view = mount_workbench(conn)

        render_hook(view, "init", %{
          "url" => "http://localhost/monitor",
          "stored" => %{
            "items" => Enum.map(items, &%{"key" => key(&1), "tenant_id" => ctx.tenant.id}),
            "selected" => nil,
            "minimised" => false,
            "pinned" => pinned
          }
        })

        view
      end

      assert pinned?(reload.([ctx.root], true))
      assert pinned?(reload.([ctx.root, ctx.child], false))
      assert unpinned?(reload.([ctx.root], false))
    end
  end

  describe "the tab a link opens" do
    test "pulses when opened and when brought forward, not when selected", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      assert_push_event(view, "workbench:opened", %{key: key})
      assert key == key(ctx.root)

      open(view, ctx.child)
      assert_push_event(view, "workbench:opened", %{})

      open(view, ctx.root)
      assert_push_event(view, "workbench:opened", %{key: ^key})

      view |> element("#workbench-tab-1-select") |> render_click()
      refute_push_event(view, "workbench:opened", %{})
    end
  end

  describe "stored tabs" do
    test "items that are not a list restore nothing", %{conn: conn} do
      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          render_hook(view, "init", %{
            "url" => "http://localhost/monitor",
            "stored" => %{"items" => "not a list"}
          })
        end)

      assert log =~ "Ignoring stored items that are not a list"
      refute has_element?(view, "#workbench-modal")
    end
  end

  describe "the page's tenant" do
    test "a page in another tenant clears the Workbench", %{conn: conn, user: user} = ctx do
      other = create_tenant()
      create_membership(user, other)
      view = mount_workbench(conn)
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      open(view, ctx.root)

      capture_log(fn ->
        render_hook(view, "page", %{"url" => "http://localhost/tests?tenant_id=#{other.id}"})
      end)

      refute has_element?(view, "#workbench-modal")
      assert_push_event(view, "workbench:persist", %{items: []})
    end

    test "a move within the tenant keeps it", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      render_hook(view, "page", %{
        "url" => "http://localhost/pipelines?tenant_id=#{ctx.tenant.id}"
      })

      render_hook(view, "page", %{"url" => "http://localhost/tests"})

      assert tab_keys(view) == [key(ctx.root)]
    end

    test "a tenant the user may not open is the user's own", %{conn: conn} = ctx do
      stranger = create_tenant()
      view = mount_workbench(conn)
      open(view, ctx.root)

      log =
        capture_log(fn ->
          render_hook(view, "page", %{"url" => "http://localhost/tests?tenant_id=#{stranger.id}"})
        end)

      assert log =~ "refused"
      assert tab_keys(view) == [key(ctx.root)]
    end
  end

  describe "a reload" do
    test "the stored tabs of the page's tenant are read again", %{conn: conn} = ctx do
      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          render_hook(view, "init", %{
            "url" => "http://localhost/monitor",
            "stored" => %{
              "items" => [
                %{"key" => key(ctx.root), "tenant_id" => ctx.tenant.id},
                %{"key" => key(ctx.child), "tenant_id" => Ecto.UUID.generate()},
                %{"key" => key(ctx.alone), "tenant_id" => ctx.tenant.id},
                %{"key" => key(ctx.grandchild), "tenant_id" => ctx.tenant.id}
              ],
              "selected" => key(ctx.grandchild),
              "minimised" => true
            }
          })
        end)

      assert log =~ "not of the page's tenant"
      assert log =~ "Not restoring #{inspect(key(ctx.alone))}"

      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "Workbench · 2")
      render_click(view, "restore", %{})
      assert tab_keys(view) == [key(ctx.root), key(ctx.grandchild)]
      assert selected_key(view) == key(ctx.grandchild)
    end

    # A deep link the page sent through the registry can open a tab before
    # the hook's `init`: the stored tabs come back beside it, it stays
    # selected, and nothing stored is lost.
    test "a tab opened before init is kept beside the stored ones", %{conn: conn} = ctx do
      other_root = create_http_exchange(ctx.tenant, %{url: "https://wb.example.test/linked"})

      linked =
        create_http_exchange(ctx.tenant, %{
          url: "https://wb.example.test/linked-child",
          parent_exchange_id: other_root.id,
          trace_id: other_root.id
        })

      view = mount_workbench(conn)
      open(view, linked)

      render_hook(view, "init", %{
        "url" => "http://localhost/monitor",
        "stored" => %{
          "items" => [%{"key" => key(ctx.root), "tenant_id" => ctx.tenant.id}],
          "selected" => key(ctx.root)
        }
      })

      assert tab_keys(view) == [key(ctx.root), key(linked)]
      assert selected_key(view) == key(linked)
    end
  end

  describe "the trace item" do
    test "opens a member's details and keeps them across a switch", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      view |> element("#p0-trace-modal-toggle-#{ctx.child.id}") |> render_click()
      assert has_element?(view, "#p0-trace-modal-detail-#{ctx.child.id}")

      open(view, ctx.grandchild)
      refute has_element?(view, "#p0-trace-modal-detail-#{ctx.child.id}")

      select_tab(view, 0)
      assert has_element?(view, "#p0-trace-modal-detail-#{ctx.child.id}")
    end

    test "a member's Open opens the member as an exchange tab after the trace",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      view |> element("#p0-trace-modal-open-#{ctx.child.id}") |> render_click()

      assert tab_keys(view) == [key(ctx.root), "exchange:#{ctx.child.id}"]
      refute_push_event(view, "workbench:navigate", %{})
    end
  end

  describe "Workbench.open/2" do
    test "reaches the Workbench of the same websocket", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      [transport] = Registry.keys(Workbench.registry(), view.pid)

      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, tenant_id: ctx.tenant.id}}

      result =
        Task.async(fn ->
          Process.put(:"$callers", [transport])
          Workbench.open(socket, key(ctx.root))
        end)
        |> Task.await()

      assert result == :ok
      assert tab_keys(view) == [key(ctx.root)]
    end

    test "says so when the websocket has no Workbench", %{tenant: tenant} do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, tenant_id: tenant.id}}

      result =
        Task.async(fn ->
          Process.put(:"$callers", [self()])
          Workbench.open(socket, "trace:#{Ecto.UUID.generate()}")
        end)
        |> Task.await()

      assert result == {:error, :not_running}
    end
  end

  describe "Workbench.on_screen/1" do
    # What a page on the same websocket reads (the assistant, at send time).
    defp on_screen(view) do
      # The page's socket, read from this process as the page's own is not.
      [transport] = Registry.keys(Workbench.registry(), view.pid)
      Workbench.on_screen(%Phoenix.LiveView.Socket{transport_pid: transport})
    end

    test "names the tab in focus, and follows selecting, splitting and minimising",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      assert on_screen(view) == %{focused: nil, shown: []}

      open(view, ctx.root)
      open(view, ctx.child)
      assert on_screen(view) == %{focused: key(ctx.child), shown: []}

      render_hook(view, "select", %{"key" => key(ctx.root)})
      assert on_screen(view) == %{focused: key(ctx.root), shown: []}

      # The focused pane's tab moves into the new pane, which takes the focus.
      render_hook(view, "split", %{"orientation" => "right"})
      %{focused: focused, shown: [other]} = on_screen(view)
      assert Enum.sort([focused, other]) == Enum.sort([key(ctx.root), key(ctx.child)])

      render_hook(view, "focus_pane", %{"pane" => if(focused == key(ctx.root), do: 0, else: 1)})
      assert %{focused: ^other, shown: [^focused]} = on_screen(view)

      view |> element("#workbench-minimise") |> render_click()
      assert on_screen(view) == %{focused: nil, shown: []}
    end

    test "is nil for a socket that is not connected" do
      assert Workbench.on_screen(%Phoenix.LiveView.Socket{}) == nil
    end
  end

  describe "Back and Forward" do
    test "opening the first tab adds an entry from the page", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)

      to = key(ctx.root)
      assert_push_event(view, "workbench:history", %{from: nil, to: ^to})
    end

    test "opening a tab over the minimised Workbench adds an entry from the page",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      assert_push_event(view, "workbench:history", _first)
      view |> element("#workbench-minimise") |> render_click()
      open(view, ctx.child)

      to = key(ctx.child)
      assert_push_event(view, "workbench:history", %{from: nil, to: ^to})
    end

    test "an entry of the page minimises the Workbench, its tabs kept",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)

      render_hook(view, "history", %{"key" => nil})
      assert_reply(view, %{closed: false})

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "Workbench · 2")
    end

    test "opening a tab beside another adds an entry from it", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      assert_push_event(view, "workbench:history", _first)
      open(view, ctx.child)

      from = key(ctx.root)
      to = key(ctx.child)
      assert_push_event(view, "workbench:history", %{from: ^from, to: ^to})
    end

    test "selecting another tab adds an entry; the tab on screen adds none",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)
      assert_push_event(view, "workbench:history", _first)
      assert_push_event(view, "workbench:history", _opened)

      select_tab(view, 1)
      refute_push_event(view, "workbench:history", _payload)

      select_tab(view, 0)
      from = key(ctx.child)
      to = key(ctx.root)
      assert_push_event(view, "workbench:history", %{from: ^from, to: ^to})
    end

    test "an entry's tab is selected again, shown, with no entry of its own",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)
      assert_push_event(view, "workbench:history", _first)
      assert_push_event(view, "workbench:history", _opened)
      view |> element("#workbench-minimise") |> render_click()

      render_hook(view, "history", %{"key" => key(ctx.root)})
      assert_reply(view, %{closed: false})

      assert selected_key(view) == key(ctx.root)
      assert has_element?(view, "#workbench-modal")
      assert tab_keys(view) == [key(ctx.root), key(ctx.child)]
      refute_push_event(view, "workbench:history", _payload)
    end

    test "an entry's tab closed since stays closed, and the reply says so", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.root)
      open(view, ctx.child)
      close_tab(view, 0)

      render_hook(view, "history", %{"key" => key(ctx.root)})
      assert_reply(view, %{closed: true})

      assert tab_keys(view) == [key(ctx.child)]
      assert selected_key(view) == key(ctx.child)
    end
  end
end
