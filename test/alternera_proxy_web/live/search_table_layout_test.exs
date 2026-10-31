defmodule AlterneraProxyWeb.SearchTableLayoutTest do
  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Search.{SavedSearch, TableLayout, TableLayoutDefault}
  alias AlterneraProxyWeb.Search.{ExtraColumns, Targets}

  @table "#resizable-table-http-exchanges-stream"
  # Whichever type's table is on the page.
  @any_table "#search-table-view [data-table-id]"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Layout UI Tenant #{System.unique_integer([:positive])}"})
    user = create_user(%{current_tenant_id: tenant.id})
    other = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, other: other}
  end

  defp create_layout(tenant, user, attrs) do
    attrs =
      Map.merge(
        %{
          name: "Layout #{System.unique_integer([:positive])}",
          search_type: "http",
          columns: [%{key: "status", width: 140}, %{key: "url", width: nil}]
        },
        attrs
      )

    {:ok, layout} = TableLayout.create(attrs, actor: user, tenant: tenant.id)
    layout
  end

  # The layout the table was given, decoded; nil for the built-in columns.
  defp table_layout(view) do
    case view
         |> element(@any_table)
         |> render()
         |> LazyHTML.from_fragment()
         |> LazyHTML.attribute("data-layout") do
      [json] -> Jason.decode!(json)
      [] -> nil
    end
  end

  defp shown_keys(view), do: Enum.map(table_layout(view)["columns"], & &1["key"])

  defp open_dialog(view) do
    view |> element("#search-columns-button") |> render_click()
    assert has_element?(view, "#search-columns-modal")
  end

  test "the table opens with the built-in columns and no layout", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    assert has_element?(view, "#search-columns-button")
    assert table_layout(view) == nil
    assert has_element?(view, ~s(#{@table}[data-widths-event="table_column_widths"]))
  end

  test "hiding and moving columns changes the table's layout, unsaved", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")
    open_dialog(view)

    view |> element("#table-layout-toggle-method") |> render_click()
    refute "method" in shown_keys(view)
    assert "method" in table_layout(view)["hidden"]

    view |> element("#table-layout-up-url") |> render_click()
    assert ["url", "timestamp" | _] = shown_keys(view)

    assert has_element?(view, "#search-columns-modified")
    assert has_element?(view, "#table-layout-modified")
  end

  test "a drag reorders the shown columns; a stale list is ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")
    open_dialog(view)
    view |> element("#table-layout-toggle-method") |> render_click()
    keys = shown_keys(view)

    view
    |> element("#table-layout-columns")
    |> render_hook("reorder_table_columns", %{"keys" => Enum.reverse(keys)})

    assert shown_keys(view) == Enum.reverse(keys)

    view
    |> element("#table-layout-columns")
    |> render_hook("reorder_table_columns", %{"keys" => ["url"]})

    assert shown_keys(view) == Enum.reverse(keys)
  end

  test "the last column cannot be hidden", %{conn: conn, tenant: tenant, user: user} do
    layout = create_layout(tenant, user, %{columns: [%{key: "url"}]})
    {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")
    open_dialog(view)

    view |> element("#table-layout-toggle-url") |> render_click()
    assert shown_keys(view) == ["url"]
  end

  test "Save as new stores the columns and widths on screen and selects the layout", %{
    conn: conn,
    tenant: tenant,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/search")

    # The hook reports the browser's widths on mount.
    view |> element(@table) |> render_hook("table_column_widths", %{"widths" => %{"url" => 400}})

    open_dialog(view)
    view |> element("#table-layout-toggle-size") |> render_click()

    view
    |> form("#table-layout-save-as-form", %{"name" => "No sizes"})
    |> render_submit()

    [layout] = Ash.read!(TableLayout, actor: user, tenant: tenant.id)
    assert layout.name == "No sizes"
    assert %{"key" => "url", "width" => 400} in layout.columns
    refute Enum.any?(layout.columns, &(&1["key"] == "size"))

    assert_patch(view)
    assert render(view) =~ "table_layout=#{layout.id}"
    refute has_element?(view, "#table-layout-modified")
    assert has_element?(view, "#table-layout-delete")
  end

  test "a resize on a layout is an unsaved change; Save writes it", %{
    conn: conn,
    tenant: tenant,
    user: user
  } do
    layout = create_layout(tenant, user, %{})
    {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")

    assert table_layout(view)["columns"] == [
             %{"key" => "status", "width" => 140, "display" => "block"},
             %{"key" => "url", "width" => nil, "display" => "block"}
           ]

    # The mount report repeats the layout's own widths: no change.
    view
    |> element(@table)
    |> render_hook("table_column_widths", %{"widths" => %{"status" => 140}})

    refute has_element?(view, "#search-columns-modified")

    view
    |> element(@table)
    |> render_hook("table_column_widths", %{"widths" => %{"status" => 200}})

    assert has_element?(view, "#search-columns-modified")

    open_dialog(view)
    view |> element("#table-layout-save") |> render_click()

    assert %{columns: [%{"key" => "status", "width" => 200}, %{"key" => "url", "width" => nil}]} =
             Ash.reload!(layout, authorize?: false)

    refute has_element?(view, "#search-columns-modified")
  end

  describe "the toolbar's Save and the dialog's Use and Cancel" do
    test "a width set on the built-in columns makes them an unsaved layout; Save asks for a name",
         %{conn: conn, tenant: tenant, user: user} do
      {:ok, view, _html} = live(conn, ~p"/search")
      refute has_element?(view, "#search-columns-save")

      # The hook's report on mount: no widths, nothing changes.
      view |> element(@table) |> render_hook("table_column_widths", %{"widths" => %{}})
      assert table_layout(view) == nil

      view
      |> element(@table)
      |> render_hook("table_column_widths", %{"widths" => %{"status" => 210}})

      assert %{"columns" => columns} = table_layout(view)
      assert %{"key" => "status", "width" => 210, "display" => "block"} in columns
      assert has_element?(view, "#search-columns-save", "Save as…")

      view |> element("#search-columns-save") |> render_click()
      assert has_element?(view, "#search-columns-modal")
      assert has_element?(view, "#table-layout-save-as-form input[name=name][autofocus]")

      view |> form("#table-layout-save-as-form", %{"name" => "Wider status"}) |> render_submit()

      assert [%{name: "Wider status", columns: saved}] =
               Ash.read!(TableLayout, actor: user, tenant: tenant.id)

      assert %{"key" => "status", "width" => 210} in saved
      refute has_element?(view, "#search-columns-save")
    end

    test "on the viewer's own layout Save writes the changes into it at once", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      layout = create_layout(tenant, user, %{})
      {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")

      view
      |> element(@table)
      |> render_hook("table_column_widths", %{"widths" => %{"status" => 300}})

      assert has_element?(view, "#search-columns-save", "Save")

      view |> element("#search-columns-save") |> render_click()

      refute has_element?(view, "#search-columns-modal")
      refute has_element?(view, "#search-columns-save")

      assert %{columns: [%{"key" => "status", "width" => 300} | _]} =
               Ash.reload!(layout, authorize?: false)
    end

    test "Cancel takes back what the dialog changed; Use keeps it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")

      open_dialog(view)
      view |> element("#table-layout-toggle-method") |> render_click()
      refute "method" in shown_keys(view)
      view |> element("#table-layout-cancel") |> render_click()

      refute has_element?(view, "#search-columns-modal")
      assert table_layout(view) == nil
      refute has_element?(view, "#search-columns-save")

      open_dialog(view)
      view |> element("#table-layout-toggle-method") |> render_click()
      view |> element("#table-layout-use") |> render_click()

      refute has_element?(view, "#search-columns-modal")
      refute "method" in shown_keys(view)
      assert has_element?(view, "#search-columns-save")
    end

    test "Cancel does not take back a save made in the dialog", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/search")
      open_dialog(view)
      view |> element("#table-layout-toggle-method") |> render_click()
      view |> form("#table-layout-save-as-form", %{"name" => "No method"}) |> render_submit()
      view |> element("#table-layout-cancel") |> render_click()

      [layout] = Ash.read!(TableLayout, actor: user, tenant: tenant.id)
      refute "method" in shown_keys(view)
      assert render(view) =~ "table_layout=#{layout.id}"
    end
  end

  defp list_keys_available(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#table-layout-available li[data-key]")
    |> Enum.map(fn row -> row |> LazyHTML.attribute("data-key") |> hd() end)
  end

  describe "the dialog's rows" do
    defp list_keys(view, list) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{list} li[data-key]")
      |> Enum.map(fn row -> row |> LazyHTML.attribute("data-key") |> hd() end)
    end

    defp dialog_rows(view), do: list_keys(view, "#table-layout-columns")

    test "a column removed goes to Available, one added to the end of Shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")
      open_dialog(view)
      assert Enum.take(dialog_rows(view), 3) == ["timestamp", "url", "method"]
      refute "client-ip" in dialog_rows(view)
      assert "client-ip" in list_keys(view, "#table-layout-available")

      view |> element("#table-layout-columns #table-layout-toggle-url") |> render_click()
      refute "url" in dialog_rows(view)
      assert "url" in list_keys(view, "#table-layout-available")
      refute "url" in shown_keys(view)

      view |> element("#table-layout-available #table-layout-toggle-client-ip") |> render_click()
      assert List.last(dialog_rows(view)) == "client-ip"
      refute "client-ip" in list_keys(view, "#table-layout-available")
      assert List.last(shown_keys(view)) == "client-ip"
    end

    test "Available is sorted by label, and a removed column takes its place in it", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/search")
      open_dialog(view)

      labels = fn ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#table-layout-available li[data-key] span.truncate")
        |> Enum.map(&LazyHTML.text/1)
      end

      assert labels.() == Enum.sort_by(labels.(), &String.downcase/1)

      view |> element("#table-layout-columns #table-layout-toggle-method") |> render_click()
      assert "Method" in labels.()
      assert labels.() == Enum.sort_by(labels.(), &String.downcase/1)
    end

    test "choosing another layout lists its columns afresh", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      layout = create_layout(tenant, user, %{})
      {:ok, view, _html} = live(conn, ~p"/search")
      open_dialog(view)
      view |> element("#table-layout-toggle-url") |> render_click()

      view |> form("#table-layout-select-form", %{"layout_id" => layout.id}) |> render_change()
      assert Enum.take(dialog_rows(view), 2) == ["status", "url"]
    end
  end

  describe "review fixes" do
    test "the hook's widths report leaves the expanded rows of the URL alone", %{conn: conn} do
      # A reload of a page with an expanded row: the search has not loaded
      # the row yet when the table mounts and reports its widths.
      # The URL patch is what pruned them, so the report must not patch.
      id = "0190f0aa-0000-7000-8000-000000000001"
      {:ok, view, _html} = live(conn, ~p"/search?search_expanded=#{id}")
      assigns = fn -> :sys.get_state(view.pid).socket.assigns end
      uri = fn -> assigns.().current_uri end

      # The deep link's own search settles first (with no such row it prunes
      # the id itself, as it should).
      assert_eventually(fn -> refute assigns.().search_loading end)
      before = uri.()

      view |> element(@table) |> render_hook("table_column_widths", %{"widths" => %{}})
      view |> element("#search-columns-button") |> render_click()

      assert uri.() == before
    end

    test "a width set on the built-in columns keeps only the columns showing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")

      # The narrow-window report: the template hides the rest.
      shown = ["timestamp", "url", "method", "status", "time"]

      view
      |> element(@table)
      |> render_hook("table_column_widths", %{"widths" => %{}, "shown" => shown})

      assert table_layout(view) == nil

      view
      |> element(@table)
      |> render_hook("table_column_widths", %{"widths" => %{"status" => 200}, "shown" => shown})

      assert shown_keys(view) == shown
    end

    test "resetting the widths of an edited built-in table is the built-in table again", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/search")

      view
      |> element(@table)
      |> render_hook("table_column_widths", %{"widths" => %{"status" => 200}})

      assert has_element?(view, "#search-columns-save")

      view |> element(@table) |> render_hook("table_column_widths", %{"widths" => %{}})

      assert table_layout(view) == nil
      refute has_element?(view, "#search-columns-save")
      refute has_element?(view, "#search-columns-modified")
    end

    test "a layout the viewer cannot read is warned about once", %{
      conn: conn,
      tenant: tenant,
      other: other
    } do
      personal = create_layout(tenant, other, %{shared: false})

      # Test logging is off (config/test.exs); a module level overrides that.
      Logger.put_module_level(AlterneraProxyWeb.Search.TableLayouts, :warning)
      on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.Search.TableLayouts) end)

      {view, mount_log} =
        with_log(fn ->
          {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{personal.id}")
          view
        end)

      assert mount_log =~ "is not one this viewer can read"

      # Later patches still carry the id; none of them warns again.
      log =
        capture_log(fn ->
          render_click(view, "sort", %{"field" => "status_code", "direction" => "asc"})
          render_click(view, "sort", %{"field" => "status_code", "direction" => "desc"})
        end)

      refute log =~ "is not one this viewer can read"
    end
  end

  describe "fit and fill" do
    test "the built-in columns fit the window and the type's default column fills", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/search")
      assert has_element?(view, ~s(#{@table}[phx-hook="LayoutTable"].alternera-layout-table))

      open_dialog(view)
      assert has_element?(view, "#table-layout-fit-window[checked]")
      assert has_element?(view, ~s(#table-layout-fill-url[aria-pressed="true"]))
      assert has_element?(view, ~s(#table-layout-fill-status[aria-pressed="false"]))
    end

    test "choosing scroll and another fill column is an unsaved change that Save keeps", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      layout = create_layout(tenant, user, %{})
      {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")
      assert %{"fit" => "window", "fill" => "url"} = table_layout(view)

      open_dialog(view)
      view |> form("#table-layout-fit-form", %{"fit" => "scroll"}) |> render_change()
      view |> element("#table-layout-fill-status") |> render_click()

      assert %{"fit" => "scroll", "fill" => "status"} = table_layout(view)
      assert has_element?(view, "#table-layout-modified")

      view |> element("#table-layout-save") |> render_click()

      assert %{fit: "scroll", fill_column: "status"} = Ash.reload!(layout, authorize?: false)
      refute has_element?(view, "#table-layout-modified")
    end

    test "hiding the fill column hands the fill back to the type's default", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      layout = create_layout(tenant, user, %{fill_column: "status"})
      {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")
      assert table_layout(view)["fill"] == "status"

      open_dialog(view)
      view |> element("#table-layout-toggle-status") |> render_click()
      assert table_layout(view)["fill"] == "url"

      view |> element("#table-layout-toggle-method") |> render_click()
      view |> element("#table-layout-toggle-url") |> render_click()
      assert shown_keys(view) == ["method"]
      assert table_layout(view)["fill"] == nil
    end

    test "the arrows on the fill column turn the fill off, and Save keeps that", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      layout = create_layout(tenant, user, %{})
      {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")
      open_dialog(view)

      view |> element("#table-layout-fill-url") |> render_click()

      assert table_layout(view)["fill"] == nil
      refute has_element?(view, ~s(#table-layout-columns [aria-pressed="true"]))

      view |> element("#table-layout-save") |> render_click()
      assert %{fill_column: "none"} = Ash.reload!(layout, authorize?: false)

      view |> element("#table-layout-fill-status") |> render_click()
      assert table_layout(view)["fill"] == "status"
    end

    test "changing the fit on the built-in columns makes them an unsaved layout", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")
      open_dialog(view)

      view |> form("#table-layout-fit-form", %{"fit" => "scroll"}) |> render_change()

      assert %{"fit" => "scroll", "fill" => "url"} = table_layout(view)
      refute "client-ip" in shown_keys(view)
      assert has_element?(view, "#search-columns-modified")
    end

    test "a fit other than window or scroll is ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")
      open_dialog(view)

      render_change(view, "set_table_fit", %{"fit" => "sideways"})
      assert table_layout(view) == nil
      refute has_element?(view, "#search-columns-modified")
    end
  end

  test "Discard changes goes back to the saved layout", %{conn: conn, tenant: tenant, user: user} do
    layout = create_layout(tenant, user, %{})
    {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")
    open_dialog(view)

    view |> element("#table-layout-toggle-method") |> render_click()
    assert "method" in shown_keys(view)

    view |> element("#table-layout-discard") |> render_click()
    assert shown_keys(view) == ["status", "url"]
  end

  test "the viewer's default opens the page; table_layout=default overrides it", %{
    conn: conn,
    tenant: tenant,
    user: user
  } do
    layout = create_layout(tenant, user, %{})
    {:ok, view, _html} = live(conn, ~p"/search")
    open_dialog(view)

    view
    |> form("#table-layout-select-form", %{"layout_id" => layout.id})
    |> render_change()

    view |> element("#table-layout-set-default") |> render_click()
    assert has_element?(view, "#table-layout-is-default")

    assert [%{table_layout_id: id}] =
             Ash.read!(TableLayoutDefault, actor: user, tenant: tenant.id)

    assert id == layout.id

    {:ok, view, _html} = live(conn, ~p"/search")
    assert shown_keys(view) == ["status", "url"]

    {:ok, view, _html} = live(conn, ~p"/search?table_layout=default")
    assert table_layout(view) == nil
  end

  test "another member's personal layout is not offered; a shared one is, read-only", %{
    conn: conn,
    tenant: tenant,
    other: other
  } do
    personal = create_layout(tenant, other, %{name: "Theirs personal", shared: false})
    shared = create_layout(tenant, other, %{name: "Theirs shared", shared: true})

    {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{personal.id}")
    assert table_layout(view) == nil

    open_dialog(view)
    refute has_element?(view, ~s(#table-layout-select option[value="#{personal.id}"]))
    assert has_element?(view, ~s(#table-layout-select option[value="#{shared.id}"]))

    view
    |> form("#table-layout-select-form", %{"layout_id" => shared.id})
    |> render_change()

    view |> element("#table-layout-toggle-method") |> render_click()
    assert has_element?(view, "#table-layout-not-owned")
    refute has_element?(view, "#table-layout-save")
    refute has_element?(view, "#table-layout-delete")
  end

  test "deleting a layout falls back to the built-in columns", %{
    conn: conn,
    tenant: tenant,
    user: user
  } do
    layout = create_layout(tenant, user, %{})
    {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{layout.id}")
    open_dialog(view)

    view |> element("#table-layout-delete") |> render_click()

    assert table_layout(view) == nil
    assert [] == Ash.read!(TableLayout, actor: user, tenant: tenant.id)
  end

  describe "every search type" do
    for target <- Targets.all() do
      @target target

      test "#{inspect(target)} lists the columns its table renders, in order", %{conn: conn} do
        {:ok, view, _html} = live(conn, ~p"/search?search_type=#{@target.id()}")

        # With no rows on the page, the header cells are the only ones.
        rendered =
          view
          |> element(@any_table)
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("[data-col-id]")
          |> LazyHTML.attribute("data-col-id")

        assert rendered == Enum.map(@target.table_columns(), & &1.key)
        assert has_element?(view, "#search-columns-button")
      end
    end

    test "no two columns of a type share a key" do
      for target <- Targets.all() do
        keys = Enum.map(target.table_columns(), & &1.key)

        assert keys == Enum.uniq(keys),
               "#{inspect(target)} repeats a key: #{inspect(keys -- Enum.uniq(keys))}"
      end
    end

    test "every extra column reads a field its type selects or loads" do
      for target <- Targets.all(),
          column <- ExtraColumns.of(target.table_columns()),
          column.field do
        loaded =
          Enum.map(target.row_loads(), fn
            {name, _} -> name
            name -> name
          end)

        assert column.field in target.select_fields(%{}) or column.field in loaded,
               "#{inspect(target)}'s #{column.label} reads #{column.field}, which is neither selected nor loaded"
      end
    end

    test "an exchange's extra cells carry its values, and a URL no query string", %{
      conn: conn,
      tenant: tenant
    } do
      exchange =
        AlterneraProxy.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://origin.example/items",
          forwarded_url: "https://backend.example/items?token=s3cret",
          status_code: 200,
          response_time_us: 50_000,
          retry_count: 2,
          client_ip: "10.1.2.3",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/search?exchange_id=#{exchange.id}")

      cell = fn key ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-row-id] [data-col-id="#{key}"]))
        |> LazyHTML.text()
        |> String.trim()
      end

      assert_eventually(fn -> assert cell.("client-ip") == "10.1.2.3" end)
      assert cell.("forwarded-url") == "https://backend.example/items"
      assert cell.("retries") == "2"
      assert cell.("exchange-id") == exchange.id
      refute render(view) =~ "s3cret"
    end

    test "an extra column is hidden until a layout shows it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")

      assert has_element?(view, ~s(#search-table-view [data-col-id="client-ip"].hidden))

      open_dialog(view)
      assert "client-ip" in list_keys_available(view)
      refute has_element?(view, "#table-layout-up-client-ip")

      view |> element("#table-layout-toggle-client-ip") |> render_click()

      assert List.last(shown_keys(view)) == "client-ip"
      refute "client-ip" in table_layout(view)["hidden"]
      assert "exchange-id" in table_layout(view)["hidden"]
    end

    test "a layout belongs to its type: another type neither offers nor applies it", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      ws =
        create_layout(tenant, user, %{
          name: "WS layout",
          search_type: "websocket_messages",
          columns: [%{key: "payload-preview", width: 500}, %{key: "direction"}]
        })

      {:ok, view, _html} =
        live(conn, ~p"/search?search_type=websocket_messages&table_layout=#{ws.id}")

      assert shown_keys(view) == ["payload-preview", "direction"]
      assert "timestamp" in table_layout(view)["hidden"]

      {:ok, view, _html} = live(conn, ~p"/search?table_layout=#{ws.id}")
      assert table_layout(view) == nil
      open_dialog(view)
      refute has_element?(view, ~s(#table-layout-select option[value="#{ws.id}"]))
    end

    test "editing columns works on a connection type too", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search?search_type=outbound_connections")
      open_dialog(view)

      view |> element("#table-layout-toggle-close-reason") |> render_click()
      view |> element("#table-layout-up-host") |> render_click()

      assert ["connected", "host", "pool" | _] = shown_keys(view)
      refute "close-reason" in shown_keys(view)
    end
  end

  describe "saved searches" do
    test "saving links the layout on screen", %{conn: conn, tenant: tenant, user: user} do
      layout = create_layout(tenant, user, %{})
      {:ok, view, _html} = live(conn, ~p"/search?search_tab=advanced&table_layout=#{layout.id}")

      view |> element("#advanced-search-tab [phx-click=show_save_dialog]") |> render_click()
      assert has_element?(view, "#link-table-layout-checkbox")

      view
      |> form("#save-search-form", %{"name" => "With columns", "link_table_layout" => "true"})
      |> render_submit()

      [saved] = Ash.read!(SavedSearch, actor: user, tenant: tenant.id)
      assert saved.table_layout_id == layout.id
    end

    test "updating it on the built-in columns keeps its link unless unticked", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      layout = create_layout(tenant, user, %{})

      saved =
        SavedSearch
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Linked",
            query_structure: %{"comb" => "and", "cond" => [], "enabled" => true, "g" => []},
            search_mode: "advanced",
            tenant_id: tenant.id,
            user_id: user.id,
            table_layout_id: layout.id
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/search?search_tab=advanced")
      view |> element("#advanced-search-tab [phx-click=show_load_dialog]") |> render_click()

      view
      |> element(~s(button[phx-click="load_search"][phx-value-id="#{saved.id}"]))
      |> render_click()

      # Back to the built-in columns, then Update with the box as it comes.
      view
      |> element("#search-columns-button")
      |> render_click()

      view |> form("#table-layout-select-form", %{"layout_id" => ""}) |> render_change()
      view |> element("#table-layout-use") |> render_click()

      view |> element("#advanced-search-tab [phx-click=show_save_dialog]") |> render_click()
      assert has_element?(view, "#link-table-layout-checkbox[checked]")

      view
      |> form("#save-search-form", %{"name" => "Linked", "link_table_layout" => "true"})
      |> render_submit()

      assert %{table_layout_id: id} = Ash.reload!(saved, authorize?: false)
      assert id == layout.id

      view |> element("#advanced-search-tab [phx-click=show_save_dialog]") |> render_click()

      view
      |> form("#save-search-form", %{"name" => "Linked", "link_table_layout" => "false"})
      |> render_submit()

      assert %{table_layout_id: nil} = Ash.reload!(saved, authorize?: false)
    end

    test "loading one selects the layout it links", %{conn: conn, tenant: tenant, user: user} do
      layout = create_layout(tenant, user, %{})

      saved =
        SavedSearch
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Opens with columns",
            query_structure: %{"comb" => "and", "cond" => [], "enabled" => true, "g" => []},
            search_mode: "advanced",
            tenant_id: tenant.id,
            user_id: user.id,
            table_layout_id: layout.id
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/search?search_tab=advanced")
      assert table_layout(view) == nil

      view |> element("#advanced-search-tab [phx-click=show_load_dialog]") |> render_click()

      view
      |> element(~s(button[phx-click="load_search"][phx-value-id="#{saved.id}"]))
      |> render_click()

      assert shown_keys(view) == ["status", "url"]
    end
  end
end
