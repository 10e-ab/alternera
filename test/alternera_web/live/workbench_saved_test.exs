defmodule AlterneraWeb.WorkbenchSavedTest do
  @moduledoc """
  Named Workbenches (`AlterneraWeb.Workbench.Saved`,
  `docs/design/WORKBENCH_SESSIONS_DESIGN.md`): naming Scratch's tabs, the save
  after each change, switching between Workbenches and back to Scratch,
  rename and delete, one browser tab at a time, what a reload and a new
  browser tab show, and a tenant switch.

  The hook's part is the browser's; its events are pushed with
  `render_hook/3`, and the switcher's buttons, which the hook catches
  (`data-workbench-switcher`), with `toggle_switcher`.
  """

  use AlterneraWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias Alternera.Accounts.SavedWorkbench
  alias AlterneraWeb.Workbench.Saved
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)
    tenant = create_tenant()
    user = create_user(%{name: "Saved Workbench User", current_tenant_id: tenant.id})

    one = create_http_exchange(tenant, %{url: "https://saved.example.test/one"})
    two = create_http_exchange(tenant, %{url: "https://saved.example.test/two"})

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, one: one, two: two}
  end

  defp mount_workbench(conn, stored \\ nil, url \\ "http://localhost/monitor") do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => url, "stored" => stored})
    view
  end

  defp key(exchange), do: "exchange:#{exchange.id}"
  defp open(view, exchange), do: render_hook(view, "open", %{"item" => key(exchange)})

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp name_as(view, kind, name) do
    render_hook(view, "toggle_switcher", %{})
    render_hook(view, "name_form", %{"kind" => kind})

    view
    |> form("#workbench-name-form", workbench: %{name: name})
    |> render_submit(%{"kind" => kind})
  end

  defp switch_to(view, id) do
    render_hook(view, "toggle_switcher", %{})
    view |> element("#workbench-switch-#{id}") |> render_click()
  end

  # A row's click: makes the Workbench the active one and opens it.
  defp open_workbench(view, id), do: switch_to(view, id)

  # A row's tick: makes the Workbench the active one without opening it.
  defp activate(view, id) do
    render_hook(view, "toggle_switcher", %{})
    view |> element("#workbench-activate-#{id}") |> render_click()
  end

  defp saved(user, tenant) do
    SavedWorkbench
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.read!(actor: user, tenant: tenant.id)
  end

  defp saved_named(user, tenant, name), do: Enum.find(saved(user, tenant), &(&1.name == name))

  defp saved_keys(record), do: Enum.map(record.snapshot["items"], & &1["key"])

  # The pending save, now rather than after its pause.
  defp flush_save(view) do
    send(view.pid, :workbench_save)
    render(view)
  end

  describe "naming Scratch's tabs" do
    test "keeps them as a named Workbench, shown in the frame", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)

      assert has_element?(view, "#workbench-name", "Scratch")

      name_as(view, "name", "erp")

      record = saved_named(ctx.user, ctx.tenant, "erp")
      assert saved_keys(record) == [key(ctx.one)]
      refute Map.has_key?(record.snapshot, "minimised")
      assert has_element?(view, "#workbench-name", "erp")
      refute has_element?(view, "#workbench-switcher")
      assert_push_event(view, "workbench:persist", %{workbench: %{name: "erp"}})
    end

    test "saves every change after a pause", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")

      open(view, ctx.two)
      flush_save(view)

      assert saved_keys(saved_named(ctx.user, ctx.tenant, "erp")) == [key(ctx.one), key(ctx.two)]
    end

    test "a name the user has already is refused under the field", ctx do
      view = mount_workbench(ctx.conn)
      {:ok, _} = Saved.create(ctx.user, ctx.tenant.id, "erp", %{})
      open(view, ctx.one)

      capture_log(fn -> name_as(view, "name", "erp") end)

      assert has_element?(view, "#workbench-name-form", "You already have a Workbench called erp")
      assert has_element?(view, "#workbench-name", "Scratch")
    end

    test "a name over 60 characters is refused", ctx do
      view = mount_workbench(ctx.conn)

      capture_log(fn -> name_as(view, "name", String.duplicate("x", 61)) end)

      assert has_element?(view, "#workbench-name-form", "Keep the name to 60 characters")
    end

    test "a blank name is refused", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)

      capture_log(fn -> name_as(view, "name", "  ") end)

      assert has_element?(view, "#workbench-name-form", "Give it a name")
      assert saved(ctx.user, ctx.tenant) == []
    end
  end

  describe "the switcher" do
    test "lists Scratch and the tenant's named Workbenches with their tabs", ctx do
      view = mount_workbench(ctx.conn)

      {:ok, _} =
        Saved.create(ctx.user, ctx.tenant.id, "google", %{
          "items" => [%{"key" => key(ctx.two), "tenant_id" => ctx.tenant.id, "pane" => 0}]
        })

      other_tenant = create_tenant()
      create_membership(ctx.user, other_tenant)
      {:ok, _} = Saved.create(ctx.user, other_tenant.id, "elsewhere", %{})

      render_hook(view, "toggle_switcher", %{})

      assert has_element?(view, "#workbench-switch-scratch[aria-current='true']")
      assert has_element?(view, "#workbench-switcher-list", "google")
      assert has_element?(view, "#workbench-switcher-list", "1 tab")
      refute has_element?(view, "#workbench-switcher-list", "elsewhere")
      assert has_element?(view, "#workbench-new[phx-value-kind='name']", "New Workbench")
      refute has_element?(view, "#workbench-save-as")

      render_hook(view, "toggle_switcher", %{})
      refute has_element?(view, "#workbench-switcher")

      # Placed above the button, it ends inside the window's top edge.
      render_hook(view, "toggle_switcher", %{"left" => 16, "bottom" => 212})

      assert has_element?(
               view,
               ~s(#workbench-switcher[style*="bottom: 212px"][style*="max-height: calc(100dvh - 212px"])
             )

      render_hook(view, "toggle_switcher", %{})
    end

    test "Scratch with tabs offers both Save these tabs and New Workbench", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)

      render_hook(view, "toggle_switcher", %{})

      assert has_element?(view, "#workbench-save-as", "Save these tabs as")
      assert has_element?(view, "#workbench-new[phx-value-kind='new']", "New Workbench")

      view |> element("#workbench-new") |> render_click()
      view |> form("#workbench-name-form", workbench: %{name: "fresh"}) |> render_submit()

      assert tab_keys(view) == []
      assert saved_named(ctx.user, ctx.tenant, "fresh").snapshot == %{}

      open_workbench(view, "scratch")
      assert tab_keys(view) == [key(ctx.one)]
    end

    test "minimised, a tick only makes it active; its row opens it", ctx do
      view = mount_workbench(ctx.conn)

      {:ok, google} =
        Saved.create(ctx.user, ctx.tenant.id, "google", %{
          "items" => [%{"key" => key(ctx.two), "tenant_id" => ctx.tenant.id, "pane" => 0}],
          "selected" => key(ctx.two)
        })

      open(view, ctx.one)
      render_click(view, "minimise", %{})

      activate(view, google.id)

      assert has_element?(view, "#workbench-state[data-state='minimised']", "google · 1")
      refute has_element?(view, "#workbench-modal")

      render_hook(view, "toggle_switcher", %{})
      assert has_element?(view, "#workbench-activate-#{google.id}[aria-pressed='true']")
      assert has_element?(view, "#workbench-activate-scratch[aria-pressed='false']")
      view |> element("#workbench-switch-#{google.id}") |> render_click()

      assert tab_keys(view) == [key(ctx.two)]
      assert has_element?(view, "#workbench-state[data-state='open']")
    end

    test "minimised, the active Workbench's row opens it", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      render_click(view, "minimise", %{})

      switch_to(view, "scratch")

      assert has_element?(view, "#workbench-modal")
      assert tab_keys(view) == [key(ctx.one)]
    end

    test "open, choosing an empty Workbench keeps the frame up, empty", ctx do
      view = mount_workbench(ctx.conn)
      {:ok, empty} = Saved.create(ctx.user, ctx.tenant.id, "empty", %{})
      open(view, ctx.one)

      switch_to(view, empty.id)

      assert tab_keys(view) == []
      assert has_element?(view, "#workbench-modal #workbench-empty", "No tabs in empty")
      assert has_element?(view, "#workbench-state[data-state='open']")

      # Open a tab: it lands in the empty one, in the frame.
      open(view, ctx.two)
      assert tab_keys(view) == [key(ctx.two)]
      refute has_element?(view, "#workbench-empty")
    end

    test "tabs read back into an empty open frame clear it, so Close all closes", ctx do
      view = mount_workbench(ctx.conn)
      {:ok, empty} = Saved.create(ctx.user, ctx.tenant.id, "empty", %{})
      open(view, ctx.one)
      switch_to(view, empty.id)
      assert has_element?(view, "#workbench-empty")

      # A reconnect's init reads tabs back (`restore/2`), past `change/2`.
      render_hook(view, "init", %{
        "url" => "http://localhost/monitor",
        "stored" => %{
          "items" => [%{"key" => key(ctx.two), "tenant_id" => ctx.tenant.id, "pane" => 0}],
          "selected" => key(ctx.two)
        }
      })

      assert tab_keys(view) == [key(ctx.two)]

      view |> element("#workbench-close-all") |> render_click()

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench-state[data-state='empty']")
    end

    test "a tick on a Workbench another browser tab shows warns that it moves", ctx do
      first = mount_workbench(ctx.conn)
      open(first, ctx.one)
      name_as(first, "name", "erp")
      erp = saved_named(ctx.user, ctx.tenant, "erp")

      second = mount_workbench(ctx.conn)
      render_hook(second, "toggle_switcher", %{})

      assert has_element?(
               second,
               "#workbench-activate-#{erp.id}[title^='Shown in another browser tab']"
             )
    end

    test "minimised, ticking an empty Workbench leaves the frame closed", ctx do
      view = mount_workbench(ctx.conn)
      {:ok, empty} = Saved.create(ctx.user, ctx.tenant.id, "empty", %{})
      open(view, ctx.one)
      render_click(view, "minimise", %{})

      activate(view, empty.id)

      refute has_element?(view, "#workbench-modal")
      assert has_element?(view, "#workbench-state[data-state='empty']")

      # Its row opens it empty; Escape minimises it again.
      switch_to(view, empty.id)
      assert has_element?(view, "#workbench-empty")

      view |> element("#workbench-modal") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, "#workbench-modal")
    end

    test "minimised, Scratch offers New Workbench but not Save these tabs", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      render_click(view, "minimise", %{})

      render_hook(view, "toggle_switcher", %{})

      refute has_element?(view, "#workbench-save-as")
      assert has_element?(view, "#workbench-new[phx-value-kind='new']", "New Workbench")
    end

    test "switching shows the other's tabs and keeps Scratch's to come back to", ctx do
      view = mount_workbench(ctx.conn)

      {:ok, google} =
        Saved.create(ctx.user, ctx.tenant.id, "google", %{
          "items" => [%{"key" => key(ctx.two), "tenant_id" => ctx.tenant.id, "pane" => 0}],
          "selected" => key(ctx.two)
        })

      open(view, ctx.one)

      switch_to(view, google.id)

      assert tab_keys(view) == [key(ctx.two)]
      assert has_element?(view, "#workbench-name", "google")
      assert has_element?(view, "#workbench-modal")

      render_hook(view, "toggle_switcher", %{})
      assert has_element?(view, "#workbench-switch-scratch", "1 tab")
      view |> element("#workbench-switch-scratch") |> render_click()

      assert tab_keys(view) == [key(ctx.one)]
      assert has_element?(view, "#workbench-name", "Scratch")
    end

    test "switching away saves the named Workbench left", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")
      open(view, ctx.two)

      switch_to(view, "scratch")

      assert saved_keys(saved_named(ctx.user, ctx.tenant, "erp")) == [key(ctx.one), key(ctx.two)]
      assert tab_keys(view) == []
    end

    test "a tab that no longer opens is left out, and said so", ctx do
      view = mount_workbench(ctx.conn)

      {:ok, erp} =
        Saved.create(ctx.user, ctx.tenant.id, "erp", %{
          "items" => [
            %{"key" => key(ctx.one), "tenant_id" => ctx.tenant.id, "pane" => 0},
            %{"key" => "exchange:#{Ecto.UUID.generate()}", "tenant_id" => ctx.tenant.id}
          ]
        })

      capture_log(fn -> open_workbench(view, erp.id) end)

      assert tab_keys(view) == [key(ctx.one)]
      assert_push_event(view, "notification", %{message: "1 tab no longer open" <> _})
    end

    test "New Workbench starts one with no tab", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")

      name_as(view, "new", "google")

      assert tab_keys(view) == []
      assert saved_named(ctx.user, ctx.tenant, "google").snapshot == %{}
      assert saved_keys(saved_named(ctx.user, ctx.tenant, "erp")) == [key(ctx.one)]

      open(view, ctx.two)
      assert has_element?(view, "#workbench-name", "google")
    end

    test "Rename renames the one shown", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")

      name_as(view, "rename", "ERP Cloud")

      assert has_element?(view, "#workbench-name", "ERP Cloud")
      assert saved_named(ctx.user, ctx.tenant, "ERP Cloud")
      refute saved_named(ctx.user, ctx.tenant, "erp")
    end

    test "Delete brings Scratch's kept tabs back beside the deleted one's", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.two)
      {:ok, erp} = Saved.create(ctx.user, ctx.tenant.id, "erp", %{})
      switch_to(view, erp.id)
      open(view, ctx.one)

      render_hook(view, "toggle_switcher", %{})
      view |> element("#workbench-delete") |> render_click()

      assert Enum.sort(tab_keys(view)) == Enum.sort([key(ctx.one), key(ctx.two)])
      render_hook(view, "toggle_switcher", %{})
      assert has_element?(view, "#workbench-switch-scratch[aria-current='true']")
      assert_push_event(view, "workbench:persist", %{workbench: nil, scratch: nil})
    end

    test "naming the tabs of a named one keeps them under the new name and lets the old go",
         ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")
      erp = saved_named(ctx.user, ctx.tenant, "erp")

      render_hook(view, "name_form", %{"kind" => "name"})

      view
      |> form("#workbench-name-form", workbench: %{name: "erp copy"})
      |> render_submit(%{"kind" => "name"})

      assert has_element?(view, "#workbench-name", "erp copy")
      refute Saved.held_elsewhere?(erp.id)
    end

    test "a save that finds its row deleted elsewhere falls back to Scratch", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")
      :ok = Saved.delete(ctx.user, saved_named(ctx.user, ctx.tenant, "erp"))
      open(view, ctx.two)

      capture_log(fn -> flush_save(view) end)

      assert has_element?(view, "#workbench-name", "Scratch")
      assert tab_keys(view) == [key(ctx.one), key(ctx.two)]
      assert_push_event(view, "notification", %{message: "The Workbench erp is gone" <> _})
    end

    test "Delete deletes it and leaves its tabs open, in Scratch", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")

      render_hook(view, "toggle_switcher", %{})
      view |> element("#workbench-delete") |> render_click()

      assert saved(ctx.user, ctx.tenant) == []
      assert tab_keys(view) == [key(ctx.one)]
      assert has_element?(view, "#workbench-name", "Scratch")
    end
  end

  describe "the command palette" do
    # The palette scans the page; the Workbench offers a switch to every
    # other Workbench as a visually hidden list beside its frame.
    test "lists a switch to Scratch and to every other named Workbench", ctx do
      view = mount_workbench(ctx.conn)

      assert has_element?(
               view,
               "#workbench-palette-entries[data-palette-section='Workbench'][data-palette-global]"
             )

      refute has_element?(view, "#workbench-palette-switch-scratch")

      open(view, ctx.one)
      name_as(view, "name", "erp")

      assert has_element?(view, "#workbench-palette-switch-scratch", "Switch Workbench: Scratch")
      refute has_element?(view, "#workbench-palette-entries", "Switch Workbench: erp")

      # One named elsewhere shows once the list is read again: here, as the
      # switcher opens.
      {:ok, google} = Saved.create(ctx.user, ctx.tenant.id, "google", %{})
      refute has_element?(view, "#workbench-palette-switch-#{google.id}")

      render_hook(view, "toggle_switcher", %{})

      assert has_element?(
               view,
               "#workbench-palette-switch-#{google.id}",
               "Switch Workbench: google"
             )
    end

    test "an entry switches to its Workbench", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)

      {:ok, google} =
        Saved.create(ctx.user, ctx.tenant.id, "google", %{
          "items" => [%{"key" => key(ctx.two), "tenant_id" => ctx.tenant.id, "pane" => 0}],
          "selected" => key(ctx.two)
        })

      render_hook(view, "toggle_switcher", %{})
      render_hook(view, "toggle_switcher", %{})
      view |> element("#workbench-palette-switch-#{google.id}") |> render_click()

      assert tab_keys(view) == [key(ctx.two)]
      assert has_element?(view, "#workbench-name", "google")
      refute has_element?(view, "#workbench-palette-switch-#{google.id}")

      view |> element("#workbench-palette-switch-scratch") |> render_click()
      assert tab_keys(view) == [key(ctx.one)]
      assert has_element?(view, "#workbench-name", "Scratch")
    end
  end

  describe "No Workbench" do
    defp none?(view), do: has_element?(view, "#workbench-state[data-none=true]")

    test "is the list's first row, and choosing it keeps the tabs", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      refute none?(view)

      switch_to(view, "none")

      assert none?(view)
      assert has_element?(view, "#workbench-state[data-name='No Workbench'][data-count='0']")
      assert tab_keys(view) == []

      assert_push_event(view, "notification", %{
        message: "No Workbench is selected. Items open as pages. Your tabs are kept."
      })

      assert_push_event(view, "workbench:persist", %{none: true, scratch: %{"items" => [_]}})

      render_hook(view, "toggle_switcher", %{})
      assert has_element?(view, "#workbench-switcher li:first-child #workbench-activate-none")
      assert has_element?(view, "#workbench-switch-none[aria-current=true]")
      refute has_element?(view, "#workbench-switch-scratch[aria-current]")
      assert has_element?(view, "#workbench-switch-scratch", "1 tab")
      render_hook(view, "toggle_switcher", %{})

      switch_to(view, "scratch")
      refute none?(view)
      assert tab_keys(view) == [key(ctx.one)]
    end

    test "opens what is asked for as its page, from a link or the server", ctx do
      view = mount_workbench(ctx.conn)
      switch_to(view, "none")
      path = AlterneraWeb.Workbench.item_path(key(ctx.one), ctx.tenant.id)

      open(view, ctx.one)
      assert_push_event(view, "workbench:navigate", %{href: ^path})

      send(view.pid, {:workbench_open, key(ctx.one), ctx.tenant.id})
      assert_push_event(view, "workbench:navigate", %{href: ^path})
      assert tab_keys(view) == []
    end

    test "says so when there is no page", ctx do
      view = mount_workbench(ctx.conn)
      switch_to(view, "none")

      log =
        capture_log(fn ->
          render_hook(view, "open", %{"item" => "test:new:#{Ecto.UUID.generate()}"})
        end)

      assert log =~ "has no page to open"
      assert_push_event(view, "notification", %{type: "error"})
    end

    test "hands the page what was sent to the item, once", ctx do
      view = mount_workbench(ctx.conn)
      switch_to(view, "none")
      item = key(ctx.one)

      send(view.pid, {:workbench_open, item, ctx.tenant.id})
      send(view.pid, {:workbench_item, item, :first})
      send(view.pid, {:workbench_item, item, :second})
      send(view.pid, {:workbench_handoff, item, self()})
      assert_receive {:workbench_item, ^item, :first}
      assert_receive {:workbench_item, ^item, :second}

      send(view.pid, {:workbench_handoff, item, self()})
      render(view)
      refute_received {:workbench_item, ^item, _message}
    end

    # What the hook pushes for a page's Open in Workbench.
    defp ask_which(view, exchange),
      do: render_hook(view, "toggle_switcher", %{"item" => key(exchange)})

    test "an item's page asks which Workbench it opens in, and opens there", ctx do
      {:ok, erp} = Saved.create(ctx.user, ctx.tenant.id, "erp", %{})
      view = mount_workbench(ctx.conn)
      switch_to(view, "none")

      ask_which(view, ctx.one)
      assert has_element?(view, "#workbench-switcher[aria-label='Open in Workbench']")
      refute has_element?(view, "#workbench-switch-none")
      refute has_element?(view, "#workbench-activate-scratch")

      view |> element("#workbench-switch-#{erp.id}") |> render_click()
      refute has_element?(view, "#workbench-switcher")
      assert has_element?(view, "#workbench-state[data-name='erp'][data-state='open']")
      assert tab_keys(view) == [key(ctx.one)]
    end

    test "an item's page opens in Scratch beside the tabs kept there", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.two)
      switch_to(view, "none")

      ask_which(view, ctx.one)
      view |> element("#workbench-switch-scratch") |> render_click()
      assert Enum.sort(tab_keys(view)) == Enum.sort([key(ctx.one), key(ctx.two)])
    end

    test "an item's page opens in a Workbench named there and then", ctx do
      view = mount_workbench(ctx.conn)
      switch_to(view, "none")
      ask_which(view, ctx.one)
      view |> element("#workbench-new") |> render_click()
      view |> form("#workbench-name-form", workbench: %{name: "fresh"}) |> render_submit()

      assert has_element?(view, "#workbench-state[data-name='fresh'][data-count='1']")
      assert tab_keys(view) == [key(ctx.one)]
    end

    test "the page whose item is a tab now goes back to its list", ctx do
      view = mount_workbench(ctx.conn)
      from_page = %{"item" => key(ctx.one), "behind" => "/search?q=a"}
      render_hook(view, "open", from_page)
      assert_push_event(view, "workbench:behind", %{href: "/search?q=a"})
      assert tab_keys(view) == [key(ctx.one)]

      switch_to(view, "none")
      render_hook(view, "toggle_switcher", %{from_page | "behind" => "/monitor"})
      view |> element("#workbench-switch-scratch") |> render_click()
      assert_push_event(view, "workbench:behind", %{href: "/monitor"})

      # Not when there is no tab: the page is then the only one.
      gone = "exchange:#{Ecto.UUID.generate()}"
      capture_log(fn -> render_hook(view, "open", %{"item" => gone, "behind" => "/tests"}) end)
      refute_push_event(view, "workbench:behind", %{href: "/tests"})
    end

    test "closing the question forgets the item", ctx do
      view = mount_workbench(ctx.conn)
      switch_to(view, "none")
      ask_which(view, ctx.one)
      view |> element("#workbench-switcher-close") |> render_click()

      switch_to(view, "scratch")
      assert tab_keys(view) == []
    end

    test "what no page asked for is dropped when a Workbench is chosen", ctx do
      view = mount_workbench(ctx.conn)
      view |> element("#workbench-palette-switch-none") |> render_click()
      item = key(ctx.one)
      send(view.pid, {:workbench_open, item, ctx.tenant.id})
      send(view.pid, {:workbench_item, item, :first})

      view |> element("#workbench-palette-switch-scratch") |> render_click()
      assert_push_event(view, "workbench:choice", %{none: false})
      open(view, ctx.one)
      send(view.pid, {:workbench_item, item, :second})

      send(view.pid, {:workbench_handoff, item, self()})
      render(view)
      refute_received {:workbench_item, ^item, _message}
    end

    test "a named Workbench is saved and let go, and comes back from its row", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")
      record = saved_named(ctx.user, ctx.tenant, "erp")
      open(view, ctx.two)

      view |> element("#workbench-palette-switch-none") |> render_click()
      assert none?(view)
      refute has_element?(view, "#workbench-palette-switch-none")
      assert length(saved_keys(saved_named(ctx.user, ctx.tenant, "erp"))) == 2

      open_workbench(view, record.id)
      refute none?(view)
      assert length(tab_keys(view)) == 2
    end

    test "asks first when a tab's changes would be lost", ctx do
      client = create_client(ctx.tenant, %{display_name: "Billing service"})
      admin = create_user(%{current_tenant_id: ctx.tenant.id, role: :tenant_admin})
      view = mount_workbench(log_in_user(build_conn(), admin))
      render_hook(view, "open", %{"item" => "client:#{ctx.tenant.id}:#{client.id}"})

      view
      |> form("#p0-client-name-form", %{"user" => %{"display_name" => "Renamed"}})
      |> render_change()

      switch_to(view, "none")
      refute none?(view)
      assert has_element?(view, "#wb-client-close-question")

      view |> element("#wb-client-discard-close") |> render_click()
      switch_to(view, "none")
      assert none?(view)
    end

    test "a reload stays there; a new browser tab starts there by the last choice", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")
      GenServer.stop(view.pid)

      {:ok, view, _html} = live_isolated(ctx.conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/monitor",
        "none" => true,
        "stored" => nil
      })

      assert none?(view)
      assert tab_keys(view) == []
    end

    test "New Workbench starts one from there", ctx do
      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      switch_to(view, "none")
      name_as(view, "new", "fresh")

      refute none?(view)
      assert has_element?(view, "#workbench-state[data-name=fresh]")
      switch_to(view, "scratch")
      assert tab_keys(view) == [key(ctx.one)]
    end
  end

  describe "one browser tab at a time" do
    test "showing it in a second browser tab moves it there; the first keeps its tabs", ctx do
      first = mount_workbench(ctx.conn)
      open(first, ctx.one)
      name_as(first, "name", "erp")
      erp = saved_named(ctx.user, ctx.tenant, "erp")

      second = mount_workbench(ctx.conn)

      render_hook(second, "toggle_switcher", %{})
      assert has_element?(second, "#workbench-switch-#{erp.id}", "other tab")
      second |> element("#workbench-switch-#{erp.id}") |> render_click()

      assert has_element?(second, "#workbench-name", "erp")
      assert tab_keys(second) == [key(ctx.one)]

      assert has_element?(first, "#workbench-name", "Scratch")
      assert tab_keys(first) == [key(ctx.one)]
      assert_push_event(first, "notification", %{message: "The Workbench erp is open" <> _})
    end

    test "the first browser tab's last change, not saved yet, moves with it", ctx do
      first = mount_workbench(ctx.conn)
      open(first, ctx.one)
      name_as(first, "name", "erp")
      erp = saved_named(ctx.user, ctx.tenant, "erp")
      # Within the pause before the save.
      open(first, ctx.two)

      second = mount_workbench(ctx.conn)
      open_workbench(second, erp.id)

      assert tab_keys(second) == [key(ctx.one), key(ctx.two)]
      assert saved_keys(saved_named(ctx.user, ctx.tenant, "erp")) == [key(ctx.one), key(ctx.two)]
    end

    test "the first browser tab gets Scratch's kept tabs back beside its own", ctx do
      first = mount_workbench(ctx.conn)
      open(first, ctx.two)
      {:ok, erp} = Saved.create(ctx.user, ctx.tenant.id, "erp", %{})
      switch_to(first, erp.id)
      open(first, ctx.one)

      second = mount_workbench(ctx.conn)
      switch_to(second, erp.id)

      assert Enum.sort(tab_keys(first)) == Enum.sort([key(ctx.one), key(ctx.two)])
      assert has_element?(first, "#workbench-name", "Scratch")
    end

    test "a reload's copy of a Workbench another browser tab shows does not take it", ctx do
      first = mount_workbench(ctx.conn)
      open(first, ctx.one)
      name_as(first, "name", "erp")
      erp = saved_named(ctx.user, ctx.tenant, "erp")

      # A duplicated browser tab: the same sessionStorage copy.
      {duplicate, log} =
        with_log(fn ->
          mount_workbench(ctx.conn, %{
            "items" => [%{"key" => key(ctx.one), "tenant_id" => ctx.tenant.id, "pane" => 0}],
            "workbench" => %{"id" => erp.id, "name" => "erp"}
          })
        end)

      assert log =~ "another browser tab shows it"
      assert tab_keys(duplicate) == [key(ctx.one)]
      assert has_element?(duplicate, "#workbench-name", "Scratch")
      assert has_element?(first, "#workbench-name", "erp")
    end
  end

  describe "a reload and a new browser tab" do
    test "a reload shows the named Workbench its copy names again", ctx do
      {:ok, erp} = Saved.create(ctx.user, ctx.tenant.id, "erp", %{})

      view =
        mount_workbench(ctx.conn, %{
          "items" => [%{"key" => key(ctx.one), "tenant_id" => ctx.tenant.id, "pane" => 0}],
          "selected" => key(ctx.one),
          "workbench" => %{"id" => erp.id, "name" => "erp"},
          "scratch" => %{
            "items" => [%{"key" => key(ctx.two), "tenant_id" => ctx.tenant.id, "pane" => 0}]
          }
        })

      assert tab_keys(view) == [key(ctx.one)]
      assert has_element?(view, "#workbench-name", "erp")
      render_hook(view, "toggle_switcher", %{})
      assert has_element?(view, "#workbench-switch-scratch", "1 tab")
    end

    test "a copy naming a Workbench since deleted keeps its tabs in Scratch", ctx do
      log =
        capture_log(fn ->
          view =
            mount_workbench(ctx.conn, %{
              "items" => [%{"key" => key(ctx.one), "tenant_id" => ctx.tenant.id, "pane" => 0}],
              "workbench" => %{"id" => Ecto.UUID.generate(), "name" => "gone"}
            })

          send(self(), {:view, view})
        end)

      assert_received {:view, view}
      assert log =~ "Not showing saved Workbench"
      assert tab_keys(view) == [key(ctx.one)]
      assert has_element?(view, "#workbench-name", "Scratch")
    end

    test "a copy naming another tenant's Workbench shows the page tenant's latest", ctx do
      other_tenant = create_tenant()
      create_membership(ctx.user, other_tenant)
      {:ok, there} = Saved.create(ctx.user, other_tenant.id, "there", %{})

      {:ok, _here} =
        Saved.create(ctx.user, ctx.tenant.id, "here", %{
          "items" => [%{"key" => key(ctx.one), "tenant_id" => ctx.tenant.id, "pane" => 0}]
        })

      {view, _log} =
        with_log(fn ->
          mount_workbench(ctx.conn, %{
            "items" => [%{"key" => "exchange:x", "tenant_id" => other_tenant.id, "pane" => 0}],
            "workbench" => %{"id" => there.id, "name" => "there"}
          })
        end)

      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "here · 1")
    end

    test "a new browser tab shows the latest one no other tab shows, minimised", ctx do
      {:ok, _older} = Saved.create(ctx.user, ctx.tenant.id, "older", %{})

      {:ok, _latest} =
        Saved.create(ctx.user, ctx.tenant.id, "latest", %{
          "items" => [%{"key" => key(ctx.one), "tenant_id" => ctx.tenant.id, "pane" => 0}]
        })

      view = mount_workbench(ctx.conn)

      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "latest · 1")
      refute has_element?(view, "#workbench-modal")

      # The latest is shown in the first; the second gets the one left.
      other = mount_workbench(ctx.conn)
      render_hook(other, "toggle_switcher", %{})
      refute has_element?(other, "#workbench-switch-scratch[aria-current='true']")
      assert has_element?(other, "#workbench-switcher-list [aria-current='true']", "older")
    end

    test "with no named Workbench a new browser tab is Scratch, as before", ctx do
      view = mount_workbench(ctx.conn)

      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")
      assert_push_event(view, "workbench:persist", %{workbench: nil, items: []})
    end
  end

  describe "a tenant switch" do
    test "saves the one shown and shows the other tenant's latest, minimised", ctx do
      other_tenant = create_tenant()
      create_membership(ctx.user, other_tenant)
      there = create_http_exchange(other_tenant, %{url: "https://saved.example.test/there"})

      {:ok, _} =
        Saved.create(ctx.user, other_tenant.id, "there", %{
          "items" => [%{"key" => key(there), "tenant_id" => other_tenant.id, "pane" => 0}]
        })

      view = mount_workbench(ctx.conn)
      open(view, ctx.one)
      name_as(view, "name", "erp")
      open(view, ctx.two)

      capture_log(fn ->
        render_hook(view, "page", %{
          "url" => "http://localhost/tests?tenant_id=#{other_tenant.id}"
        })
      end)

      assert saved_keys(saved_named(ctx.user, ctx.tenant, "erp")) == [key(ctx.one), key(ctx.two)]
      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "there · 1")

      # Back: the first tenant's erp, no longer shown anywhere, comes back.
      capture_log(fn ->
        render_hook(view, "page", %{"url" => "http://localhost/tests?tenant_id=#{ctx.tenant.id}"})
      end)

      assert has_element?(view, "#workbench-state[data-state=\'minimised\']", "erp · 2")
    end
  end

  describe "no tenant" do
    # A user with no current tenant (or one whose membership was removed)
    # gets a Workbench with no tenant: a named Workbench belongs to one, so
    # the switcher lists none, rather than a read Ash refuses
    # (`TenantRequired`, logged as an error on every page load).
    setup %{conn: conn} do
      raise_module_level(Saved, :info)
      user = create_user(%{name: "No Tenant Workbench User"})
      {:ok, conn: log_in_user(conn, user), user: user}
    end

    test "lists no named Workbench, without a refused read", ctx do
      log =
        capture_log([level: :warning], fn ->
          view = mount_workbench(ctx.conn)
          assert :sys.get_state(view.pid).socket.assigns.page_tenant_id == nil

          render_hook(view, "toggle_switcher", %{})
          assert has_element?(view, "#workbench-switcher")
          assert :sys.get_state(view.pid).socket.assigns.saved_list == []
        end)

      refute log =~ "Could not list the saved Workbenches"
      refute log =~ "TenantRequired"
    end

    test "naming refuses under the name field, logged", ctx do
      view = mount_workbench(ctx.conn)

      log = capture_log([level: :warning], fn -> name_as(view, "new", "erp") end)

      assert log =~ "the page has no tenant"
      refute log =~ "TenantRequired"
      assert has_element?(view, "#workbench-name-form", "Pick a tenant to name a Workbench in")
    end

    test "Saved reads nothing and creates nothing", ctx do
      assert Saved.list(ctx.user, nil) == []
      assert Saved.latest_free(ctx.user, nil) == nil
      assert Saved.get(ctx.user, nil, Ecto.UUID.generate()) == {:error, :no_tenant}
    end
  end
end
