defmodule AlterneraWeb.ResourcesLiveTest do
  @moduledoc "The Resources page on the finance package (spec 069, T031–T036)."

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.MemberName
  alias Alternera.Licensing
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias Alternera.Resources.UIHost
  alias Alternera.Search.QueryEncoder
  alias Alternera.Search.SavedSearch
  alias AlterneraWeb.ResourcesLive

  @currencies "/resources/finance.currency"

  setup %{conn: conn} do
    tenant = create_tenant()
    # A tenant_admin membership comes with the current tenant.
    admin = create_user(%{current_tenant_id: tenant.id})

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      ctx: %{tenant_id: tenant.id, actor: admin},
      currency: Registry.get("finance.currency"),
      unit: Registry.get("finance.unit_of_measure")
    }
  end

  defp currency!(ctx, code, name, decimals \\ 2) do
    {:ok, record} =
      Records.create(Registry.get("finance.currency"), ctx, %{
        code: code,
        name: name,
        decimals: decimals
      })

    record
  end

  # Records written in one insert, as `Records` writes (its system actor),
  # for a test that needs many and is about something else.
  defp bulk_create!(ctx, name, inputs) do
    assert %Ash.BulkResult{status: :success, errors: []} =
             Ash.bulk_create(inputs, Registry.get(name).module, :create,
               tenant: ctx.tenant_id,
               actor: %{system: true},
               return_errors?: true,
               stop_on_error?: true
             )
  end

  defp codes(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#resource-records [data-field=code]")
    |> Enum.map(&LazyHTML.text/1)
    |> Enum.map(&String.trim/1)
  end

  describe "writes from another surface" do
    test "the records shown follow a create, update and delete made elsewhere", %{
      conn: conn,
      ctx: ctx,
      currency: currency
    } do
      currency!(ctx, "SEK", "Krona")
      {:ok, view, _html} = live(conn, @currencies)
      assert codes(view) == ~w(SEK)

      # As the MCP tools or the API write: through `Records`, not the page.
      eur = currency!(ctx, "EUR", "Euro")
      reload_now(view)
      assert eventually_codes(view, ~w(EUR SEK))

      {:ok, _} = Records.update(currency, ctx, eur, %{"code" => "EUX"})
      reload_now(view)
      assert eventually_codes(view, ~w(EUX SEK))

      {:ok, eux} = Records.get(currency, ctx, {:key, "EUX"})
      :ok = Records.delete(currency, ctx, eux)
      reload_now(view)
      assert eventually_codes(view, ~w(SEK))
    end

    test "another tenant's write does not reach the page", %{conn: conn, ctx: ctx} do
      currency!(ctx, "SEK", "Krona")
      {:ok, view, _html} = live(conn, @currencies)

      other = create_tenant()
      someone = create_user(%{current_tenant_id: other.id})
      currency!(%{tenant_id: other.id, actor: someone}, "EUR", "Euro")

      # The write's broadcast is sent before `Records.create/3` returns, so
      # a message for this page is in its mailbox ahead of the render below;
      # no reload pending afterwards means none was asked for and none comes.
      assert codes(view) == ~w(SEK)
      assert is_nil(:sys.get_state(view.pid).socket.assigns.records_reload)
    end
  end

  # The page reads its records again a moment (`@records_reload_ms`) after
  # a write. The write's broadcast is sent before the write returns, so a
  # render has the page take it: the reload is then pending, and is sent
  # now rather than waited for. The timer's own message comes later with
  # the same ref and finds none pending.
  defp reload_now(view) do
    render(view)
    ref = :sys.get_state(view.pid).socket.assigns.records_reload
    assert is_reference(ref), "the write did not reach the page: no reload pending"
    send(view.pid, {:reload_changed_records, ref})
  end

  defp eventually_codes(view, expected, tries \\ 40) do
    cond do
      codes(view) == expected -> true
      tries == 0 -> flunk("codes stayed #{inspect(codes(view))}, expected #{inspect(expected)}")
      true -> Process.sleep(25) && eventually_codes(view, expected, tries - 1)
    end
  end

  describe "the index" do
    test "lists the finance package's resources with their counts", %{conn: conn, ctx: ctx} do
      currency!(ctx, "SEK", "Krona")
      currency!(ctx, "EUR", "Euro")

      {:ok, view, _html} = live(conn, "/resources")

      assert has_element?(view, "#resource-package-finance")
      assert has_element?(view, "[data-row-id='finance-currency'] [data-count]", "2")
      assert has_element?(view, "[data-row-id='finance-unit_of_measure'] [data-count]", "0")
      assert has_element?(view, "[data-row-id='finance-vat_code'] [data-count]", "0")
      assert has_element?(view, "a[data-row-id='finance-currency'][href='#{@currencies}']")
    end

    test "a resource's help link opens its package's page at its section", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)

      assert has_element?(
               view,
               "#resource-help-link[href='/docs/resource-finance#currencies']"
             )
    end

    test "an unknown resource shows the list and says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/resources/finance.nope")
      assert has_element?(view, "#resources-not-found", "There is no resource finance.nope")
      assert has_element?(view, "#resource-index")
    end
  end

  describe "the grid" do
    setup %{ctx: ctx} do
      letters = Enum.map(?A..?Z, &<<&1>>)

      currencies =
        for i <- 0..54 do
          code = "Q" <> Enum.at(letters, div(i, 26)) <> Enum.at(letters, rem(i, 26))
          %{code: code, name: "Currency #{i}", decimals: rem(i, 5)}
        end

      # One bulk insert, as `Records`' own system actor, rather than 55
      # creates in every test of the grid.
      bulk_create!(ctx, "finance.currency", currencies)
      :ok
    end

    test "pages by 50", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)

      assert length(codes(view)) == 50
      assert hd(codes(view)) == "QAA"

      render_patch(view, @currencies <> "?page=2")
      assert codes(view) == ~w(QBY QBZ QCA QCB QCC)
    end

    test "sorts by a clicked heading, again the other way", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)
      heading = "#resizable-table-resource-records [data-col-id='code'][role='button']"

      view |> element(heading) |> render_click()
      assert_patch(view, @currencies <> "?dir=asc&sort=code")
      assert hd(codes(view)) == "QAA"

      view |> element(heading) |> render_click()
      assert_patch(view, @currencies <> "?dir=desc&sort=code")
      assert hd(codes(view)) == "QCC"
    end

    test "every column sorts, not only the list fields", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies <> "?sort=decimals&dir=desc")
      assert hd(codes(view)) in ~w(QAE QAJ QAO QAT QAY QBD QBI QBN QBS QBX QCC)
    end

    test "the simple search looks in the chosen columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)
      assert has_element?(view, "#resource-search-text[placeholder='Search in Code, Name']")

      view |> form("#resource-simple-search", q: "qb") |> render_change()
      assert_patch(view, @currencies <> "?q=qb")
      assert length(codes(view)) == 26
      assert has_element?(view, "#resource-search-clear:not([disabled])")

      # Name only: "Currency 1" is in the names, not in the codes.
      view |> element("#resource-search-in-button") |> render_click()
      view |> form("#resource-search-in-form") |> render_change(%{"in" => ["name"]})
      assert_patch(view, @currencies <> "?in=name&q=qb")
      assert codes(view) == []

      render_patch(view, @currencies <> "?in=name&q=currency+1")
      assert "QAB" in codes(view)

      # A number column matches a text that reads as its value.
      render_patch(view, @currencies <> "?in=decimals&q=4")
      assert Enum.all?(codes(view), &(&1 in ~w(QAE QAJ QAO QAT QAY QBD QBI QBN QBS QBX QCC)))

      view |> element("#resource-search-clear") |> render_click()
      assert length(codes(view)) == 50
    end

    test "unticking the last column to search in is refused, and the box drawn ticked again",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies <> "?in=name")
      view |> element("#resource-search-in-button") |> render_click()
      assert has_element?(view, "#resource-search-in-name-0[checked]")

      view |> form("#resource-search-in-form") |> render_change(%{"in" => []})
      assert has_element?(view, "#resource-search-in-name-1[checked]")
      refute has_element?(view, "#resource-search-in-name-0")
    end

    test "the simple text comes back after a turn in the advanced search", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies <> "?q=qb")

      view |> element("#resource-search-mode-advanced") |> render_click()
      assert_patch(view, @currencies <> "?mode=advanced")

      view |> element("#resource-search-mode-simple") |> render_click()
      assert_patch(view, @currencies <> "?q=qb")
      assert has_element?(view, "#resource-search-text[value='qb']")
    end

    test "the advanced search builds a query and runs it", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#resource-search-mode-advanced") |> render_click()
      assert_patch(view, @currencies <> "?mode=advanced")
      assert has_element?(view, "#resource-advanced-search .condition-row")

      view
      |> form("#condition-field-form--0")
      |> render_change(%{"path" => "", "index" => "0", "field" => "decimals"})

      view
      |> form("#condition-value-text-form--0")
      |> render_change(%{"path" => "", "index" => "0", "value" => "0"})

      view |> element("#resource-advanced-run") |> render_click()
      assert Enum.all?(codes(view), &(&1 in ~w(QAA QAF QAK QAP QAU QAZ QBE QBJ QBO QBT QBY QCD)))
      assert length(codes(view)) == 11
    end

    test "an advanced query with OR groups and NOT", %{conn: conn} do
      query = %{
        "combinator" => "or",
        "not" => false,
        "conditions" => [
          %{"field" => "code", "operator" => "eq", "value" => "QAA"},
          %{"field" => "code", "operator" => "starts_with", "value" => "qc"}
        ],
        "groups" => []
      }

      {:ok, view, _html} =
        live(conn, @currencies <> "?mode=advanced&adv=" <> QueryEncoder.encode(query))

      assert codes(view) == ~w(QAA QCA QCB QCC)

      negated = QueryEncoder.encode(Map.put(query, "not", true))
      render_patch(view, @currencies <> "?mode=advanced&adv=" <> negated)
      assert length(codes(view)) == 50
      refute "QAA" in codes(view)
    end

    test "a value the field cannot take shows the error", %{conn: conn} do
      query = %{
        "combinator" => "and",
        "conditions" => [%{"field" => "decimals", "operator" => "gt", "value" => "many"}],
        "groups" => []
      }

      {:ok, view, _html} =
        live(conn, @currencies <> "?mode=advanced&adv=" <> QueryEncoder.encode(query))

      assert has_element?(view, "#resource-list-error", "Decimals")
      assert codes(view) == []
    end

    test "the Columns dialog shows another column", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)
      refute has_element?(view, "#resource-records [data-col-id='id']")

      view |> element("#search-columns-button") |> render_click()
      render_click(view, "toggle_table_column", %{"key" => "id"})

      assert has_element?(view, "#resource-records [data-col-id='id']")
      assert has_element?(view, "#search-columns-modified")
    end

    test "links the resource's REST API", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)

      # With the tenant, which the API browser fills into the routes.
      assert has_element?(
               view,
               "#resource-api-link[href^='/api/json/swaggerui?tenant_id='][href$='#/finance.currency']"
             )
    end

    test "a row opened and closed in the browser logs nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)
      # The test config logs nothing; this module's warnings are what is checked.
      Logger.put_module_level(ResourcesLive, :warning)
      on_exit(fn -> Logger.delete_module_level(ResourcesLive) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          render_hook(view, "client_expanded_row", %{"id" => Ecto.UUID.generate()})
          render_hook(view, "client_collapsed_row", %{"id" => Ecto.UUID.generate()})
        end)

      refute log =~ "ignoring"
    end
  end

  describe "a belongs_to column" do
    test "shows the target's lookup key and searches by it", %{conn: conn, ctx: ctx, unit: unit} do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})

      {:ok, _g} =
        Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id, factor: "0.001"})

      {:ok, view, _html} = live(conn, "/resources/finance.unit_of_measure")
      assert has_element?(view, "[data-field=base_unit_id]", "KG")
      assert has_element?(view, "#sidebar-menu-back[href^='/resources']", "Back to Resources")
      refute render(view) =~ kg.id |> to_string() |> then(&">#{&1}<")

      render_patch(view, "/resources/finance.unit_of_measure?in=base_unit_id&q=kg")
      assert codes(view) == ["G"]

      query = %{
        "combinator" => "and",
        "conditions" => [%{"field" => "base_unit_id", "operator" => "eq", "value" => "KG"}],
        "groups" => []
      }

      render_patch(
        view,
        "/resources/finance.unit_of_measure?mode=advanced&adv=" <> QueryEncoder.encode(query)
      )

      assert codes(view) == ["G"]
    end
  end

  describe "the tree" do
    test "groups by the reference column, and by another level", %{
      conn: conn,
      ctx: ctx,
      unit: unit
    } do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})

      {:ok, _} =
        Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id, factor: "0.001"})

      {:ok, _} =
        Records.create(unit, ctx, %{code: "T", name: "Tonne", base_unit_id: kg.id, factor: "1000"})

      {:ok, view, _html} = live(conn, "/resources/finance.unit_of_measure")
      view |> element("#resource-view-toggle-tree") |> render_click()
      assert_patch(view, "/resources/finance.unit_of_measure?view=tree")

      kg_group = "#resource-tree-toggle-#{ResourcesLive.Tree.dom("KG")}"
      empty_group = "#resource-tree-toggle-#{ResourcesLive.Tree.dom("(empty)")}"
      assert has_element?(view, kg_group, "2")
      assert has_element?(view, empty_group, "1")
      refute has_element?(view, "#resource-tree-record-#{kg.id}")

      view |> element(empty_group) |> render_click()
      assert has_element?(view, "#resource-tree-record-#{kg.id}")

      view |> form("#resource-add-group-key-form") |> render_change(%{"key" => "code"})
      assert_patch(view, "/resources/finance.unit_of_measure?group=base_unit_id%2Ccode&view=tree")
      view |> element("#resource-tree-expand-all") |> render_click()

      assert has_element?(
               view,
               "#resource-tree-toggle-#{ResourcesLive.Tree.dom("KG" <> <<31>> <> "G")}"
             )
    end

    test "groups of a number column come in the numbers' order", %{
      conn: conn,
      ctx: ctx,
      unit: unit
    } do
      for {code, factor} <- [{"A", "1000"}, {"B", "2"}, {"C", "0.5"}] do
        {:ok, _} = Records.create(unit, ctx, %{code: code, name: code, factor: factor})
      end

      {:ok, view, _html} = live(conn, "/resources/finance.unit_of_measure?view=tree&group=factor")

      values =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#resource-tree div[id^=resource-tree-group-] > button")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.at(-2)))

      assert values == ~w(0.5 2 1000)
    end
  end

  defp adv(field, operator, value) do
    QueryEncoder.encode(%{
      "combinator" => "and",
      "not" => false,
      "conditions" => [%{"field" => field, "operator" => operator, "value" => value}],
      "groups" => []
    })
  end

  describe "saved searches" do
    test "saves a search, loads it again and deletes it", %{conn: conn, ctx: ctx} do
      currency!(ctx, "SEK", "Krona")
      currency!(ctx, "EUR", "Euro")

      sek_only = adv("code", "eq", "SEK")
      e_codes = adv("code", "contains", "E")

      # A Simple search offers none: saved searches are an Advanced feature.
      {:ok, view, _html} = live(conn, @currencies)
      refute has_element?(view, "#resource-saved-searches")

      {:ok, view, _html} =
        live(conn, @currencies <> "?mode=advanced&adv=#{sek_only}&sort=name&dir=desc")

      view |> element("#resource-saved-save-as") |> render_click()

      view
      |> form("#save-search-form", saved_search: %{name: "Krona only", description: ""})
      |> render_submit()

      [saved] =
        SavedSearch
        |> Ash.Query.filter(search_type == "resource:finance.currency")
        |> Ash.read!(authorize?: false, tenant: ctx.tenant_id)

      assert saved.search_mode == "advanced"
      assert saved.query_structure["sort"] == ["name", "desc"]
      assert has_element?(view, "#resource-current-saved", "Krona only")

      {:ok, view, _html} = live(conn, @currencies <> "?mode=advanced")
      assert codes(view) == ["EUR", "SEK"]
      view |> element("#resource-saved-#{saved.id}") |> render_click()
      assert codes(view) == ["SEK"]
      refute has_element?(view, "#resource-saved-modified")

      render_patch(view, @currencies <> "?mode=advanced&adv=#{e_codes}&saved=#{saved.id}")
      assert has_element?(view, "#resource-saved-modified")

      # Save keeps the change and the dialog's new name in the same search.
      view |> element("#resource-saved-update") |> render_click()

      view
      |> form("#save-search-form", saved_search: %{name: "E codes", description: "Has an E"})
      |> render_submit()

      assert [%{id: id, name: "E codes", description: "Has an E", query_structure: structure}] =
               Ash.read!(SavedSearch, authorize?: false, tenant: ctx.tenant_id)

      assert structure["query"]["conditions"] |> hd() |> Map.get("value") == "E"
      assert id == saved.id

      view |> element("#resource-saved-delete") |> render_click()
      assert [] == Ash.read!(SavedSearch, authorize?: false, tenant: ctx.tenant_id)
    end
  end

  describe "the record form" do
    test "creates a record", %{conn: conn, ctx: ctx, currency: currency} do
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#resource-new-record") |> render_click()
      assert has_element?(view, "#record-form input[name='record[decimals]'][value='2']")

      view
      |> form("#record-form", record: %{code: "NOK", name: "Krone", decimals: "2"})
      |> render_submit()

      refute has_element?(view, "#record-form")
      assert codes(view) == ["NOK"]
      assert {:ok, %{name: "Krone"}} = Records.get(currency, ctx, {:key, "NOK"})
    end

    test "a refused edit shows the error on its field and saves nothing", %{
      conn: conn,
      ctx: ctx,
      currency: currency
    } do
      sek = currency!(ctx, "SEK", "Krona")
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#record-edit-#{sek.id}") |> render_click()

      view
      |> form("#record-form", record: %{code: "sek", name: "Lower"})
      |> render_submit()

      assert has_element?(view, "#record-form")
      assert has_element?(view, "#record-field-code p.text-rose-600")
      refute has_element?(view, "#record-field-name p.text-rose-600")
      assert {:ok, %{code: "SEK", name: "Krona"}} = Records.get(currency, ctx, {:id, sek.id})
    end

    test "a duplicate key is refused on its field", %{conn: conn, ctx: ctx, currency: currency} do
      currency!(ctx, "SEK", "Krona")
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#resource-new-record") |> render_click()
      view |> form("#record-form", record: %{code: "SEK", name: "Again"}) |> render_submit()

      assert has_element?(view, "#record-form")
      assert has_element?(view, "#record-field-code p.text-rose-600")
      assert {:ok, %{count: 1}} = Records.list(currency, ctx)
    end

    test "a reference field is a select of the target's keys", %{conn: conn, ctx: ctx, unit: unit} do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})
      {:ok, view, _html} = live(conn, "/resources/finance.unit_of_measure")

      view |> element("#resource-new-record") |> render_click()
      assert has_element?(view, "#record-field-base_unit_id option[value='#{kg.id}']", "KG")

      view
      |> form("#record-form",
        record: %{code: "G", name: "Gram", base_unit_id: kg.id, factor: "0.001"}
      )
      |> render_submit()

      assert {:ok, %{base_unit_id: base}} = Records.get(unit, ctx, {:key, "G"})
      assert base == kg.id
    end
  end

  describe "a reference to another tenant" do
    test "a forged save naming another tenant's record is refused on the field", %{
      conn: conn,
      ctx: ctx,
      unit: unit
    } do
      other = create_tenant()

      {:ok, theirs} =
        Records.create(unit, %{tenant_id: other.id, actor: %{system: true}}, %{
          code: "KG",
          name: "Theirs"
        })

      {:ok, view, _html} = live(conn, "/resources/finance.unit_of_measure")

      view |> element("#resource-new-record") |> render_click()

      # Not one of the select's options: what a forged event would send.
      view
      |> element("#record-form")
      |> render_submit(%{record: %{code: "G", name: "Gram", base_unit_id: theirs.id}})

      assert has_element?(view, "#record-form")
      assert has_element?(view, "#record-field-base_unit_id p.text-rose-600")
      assert {:error, :not_found} = Records.get(unit, ctx, {:key, "G"})
    end
  end

  describe "delete" do
    test "deletes a record", %{conn: conn, ctx: ctx, currency: currency} do
      sek = currency!(ctx, "SEK", "Krona")
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#record-details-delete-#{sek.id}") |> render_click()
      assert codes(view) == []
      assert {:error, :not_found} = Records.get(currency, ctx, {:id, sek.id})
    end

    test "a referenced record is not deleted, and the message names the references", %{
      conn: conn,
      ctx: ctx,
      unit: unit
    } do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})
      {:ok, _g} = Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id})
      {:ok, view, _html} = live(conn, "/resources/finance.unit_of_measure")

      render_click(view, "toggle_expand", %{"id" => kg.id})
      view |> element("#record-details-delete-#{kg.id}") |> render_click()
      assert has_element?(view, "#resource-page-error", "Units of measure: G")
      assert {:ok, _} = Records.get(unit, ctx, {:id, kg.id})
    end
  end

  describe "history" do
    test "lists the versions, compares two and restores one", %{
      conn: conn,
      ctx: ctx,
      currency: currency
    } do
      sek = currency!(ctx, "SEK", "Krona")
      {:ok, _} = Records.update(currency, ctx, sek, %{name: "Swedish krona"})
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#record-details-history-#{sek.id}") |> render_click()
      assert has_element?(view, "#history-modal")

      {:ok, [latest, first]} = Records.versions(currency, ctx, sek.id)
      assert has_element?(view, "#version-#{latest.id}", "Updated")
      assert has_element?(view, "#version-#{first.id}", "Created")
      assert has_element?(view, "#version-#{latest.id}", "Swedish krona")
      assert has_element?(view, "#version-#{latest.id}", MemberName.shown(ctx.actor))

      view |> element("#version-select-#{latest.id}") |> render_click()
      view |> element("#version-select-#{first.id}") |> render_click()
      view |> element("#history-compare") |> render_click()
      assert has_element?(view, "#compare-name[data-differs=true]")
      assert has_element?(view, "#compare-code[data-differs=false]")

      view |> element("#version-restore-#{first.id}") |> render_click()
      assert {:ok, %{name: "Krona"}} = Records.get(currency, ctx, {:id, sek.id})
      assert {:ok, versions} = Records.versions(currency, ctx, sek.id)
      assert length(versions) == 3
      assert has_element?(view, "#history-versions li", "Updated")
    end

    test "a restore that clashes on a key shows the field's error", %{
      conn: conn,
      ctx: ctx,
      currency: currency
    } do
      sek = currency!(ctx, "SEK", "Krona")
      {:ok, _} = Records.update(currency, ctx, sek, %{code: "SEX"})
      _new_sek = currency!(ctx, "SEK", "Another krona")
      {:ok, [_latest, first]} = Records.versions(currency, ctx, sek.id)

      {:ok, view, _html} = live(conn, @currencies)
      view |> element("#record-details-history-#{sek.id}") |> render_click()
      view |> element("#version-restore-#{first.id}") |> render_click()

      assert has_element?(view, "#history-error", "Code")
      assert {:ok, %{code: "SEX"}} = Records.get(currency, ctx, {:id, sek.id})
    end

    test "a deleted record is listed and restored", %{conn: conn, ctx: ctx, currency: currency} do
      sek = currency!(ctx, "SEK", "Krona")
      :ok = Records.delete(currency, ctx, sek)
      {:ok, [deleted]} = Records.deleted(currency, ctx)

      {:ok, view, _html} = live(conn, @currencies)
      view |> element("#resource-toggle-deleted") |> render_click()
      assert has_element?(view, "#deleted-#{deleted.id}", "SEK")

      view |> element("#deleted-restore-#{deleted.id}") |> render_click()
      assert codes(view) == ["SEK"]
      assert has_element?(view, "#resource-deleted-empty")
      assert {:ok, %{name: "Krona"}} = Records.get(currency, ctx, {:id, sek.id})
    end
  end

  describe "CSV" do
    test "previews a file, then imports it and reports", %{
      conn: conn,
      ctx: ctx,
      currency: currency
    } do
      currency!(ctx, "SEK", "Krona")
      {:ok, view, _html} = live(conn, @currencies)

      view |> element("#resource-import") |> render_click()

      csv = "code,name,decimals\nSEK,Swedish krona,2\nEUR,Euro,2\nbad,Lower,2\n"

      upload =
        file_input(view, "#import-upload-form", :csv, [
          %{name: "currencies.csv", content: csv, type: "text/csv"}
        ])

      render_upload(upload, "currencies.csv")
      view |> form("#import-upload-form") |> render_submit()

      assert has_element?(view, "#import-preview")
      assert has_element?(view, "#import-row-2", "update")
      assert has_element?(view, "#import-row-3", "create")
      assert has_element?(view, "#import-row-4", "Code")
      assert {:ok, %{count: 1}} = Records.list(currency, ctx)

      view |> element("#import-run") |> render_click()
      assert has_element?(view, "#import-created", "1")
      assert has_element?(view, "#import-updated", "1")
      assert has_element?(view, "#import-failed", "1")
      assert has_element?(view, "#import-failed-4")
      assert {:ok, %{name: "Swedish krona"}} = Records.get(currency, ctx, {:key, "SEK"})
      assert {:ok, %{count: 2}} = Records.list(currency, ctx)
    end

    test "a file with an unknown column is refused as a whole", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)
      view |> element("#resource-import") |> render_click()

      upload =
        file_input(view, "#import-upload-form", :csv, [
          %{name: "c.csv", content: "code,colour\nSEK,blue\n", type: "text/csv"}
        ])

      render_upload(upload, "c.csv")
      view |> form("#import-upload-form") |> render_submit()

      assert has_element?(view, "#import-error", "colour")
      refute has_element?(view, "#import-preview")
    end

    test "the export link points at the controller", %{conn: conn} do
      {:ok, view, _html} = live(conn, @currencies)
      assert has_element?(view, "#resource-export[href='/resources/finance.currency/export.csv']")
    end
  end

  describe "the package's own UI" do
    @vat_codes "/resources/finance.vat_code"
    @units "/resources/finance.unit_of_measure"

    defp vat!(ctx, code, attrs \\ %{}) do
      {:ok, record} =
        Records.create(
          Registry.get("finance.vat_code"),
          ctx,
          Map.merge(%{code: code, rate: Decimal.new(25), country_code: "SE"}, attrs)
        )

      record
    end

    test "a record action asks, runs and reloads the table", %{conn: conn, ctx: ctx} do
      vat = vat!(ctx, "SE25")
      {:ok, view, _html} = live(conn, @vat_codes)

      view |> element("#record-details-ui-deactivate-#{vat.id}") |> render_click()
      assert has_element?(view, "[role=dialog]", "stops being offered")

      view |> element("[role=dialog] form") |> render_submit(%{})
      render_async(view)
      # The outcome is the dialog's, not a notification.
      assert has_element?(view, "[role=dialog] [id$='-outcome']", "Deactivate: done")
      # Pushed with the diff `render_async/1` waited for: already received.
      refute_push_event(view, "notification", %{message: "Deactivate: done"}, 0)

      refute Records.get(Registry.get("finance.vat_code"), ctx, {:id, vat.id})
             |> elem(1)
             |> Map.get(:active)

      # Inactive now: the menu offers Deactivate no more.
      refute has_element?(view, "#record-details-ui-deactivate-#{vat.id}")
    end

    test "a selection action runs on every record the search matches", %{conn: conn, ctx: ctx} do
      for code <- ~w(SE25 SE12), do: vat!(ctx, code, %{active: false})
      {:ok, view, _html} = live(conn, @vat_codes)

      view |> element("#resource-run-matching-activate") |> render_click()
      render_async(view)

      assert has_element?(view, "[role=dialog] [id$='-outcome']", "Activate: 2 of 2 done")

      {:ok, %{records: records}} = Records.list(Registry.get("finance.vat_code"), ctx)
      assert Enum.all?(records, & &1.active)
    end

    test "a resource action with input converts units", %{conn: conn, ctx: ctx} do
      unit = Registry.get("finance.unit_of_measure")
      {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram"})

      {:ok, _} =
        Records.create(unit, ctx, %{
          code: "KG",
          name: "Kilogram",
          base_unit_id: g.id,
          factor: 1000
        })

      {:ok, view, _html} = live(conn, @units)

      view |> element("button[phx-value-action=convert]") |> render_click()

      view
      |> element("[role=dialog] form")
      |> render_submit(%{"input" => %{"amount" => "3", "from" => "KG", "to" => "G"}})

      render_async(view)
      assert has_element?(view, "[role=dialog] [id$='-outcome']", "3 KG = 3000 G")

      # The dialog stays for another conversion, with what was typed.
      view
      |> element("[role=dialog] form")
      |> render_submit(%{"input" => %{"amount" => "2", "from" => "KG", "to" => "G"}})

      render_async(view)
      assert has_element?(view, "[role=dialog] [id$='-outcome']", "2 KG = 2000 G")
      # Pushed with the diffs `render_async/1` waited for: already received.
      refute_push_event(view, "notification", %{type: "success"}, 0)
    end

    test "a package page is listed under its package and keeps its params in the URL", %{
      conn: conn,
      ctx: ctx
    } do
      vat!(ctx, "SE25")
      vat!(ctx, "NO25", %{country_code: "NO"})

      {:ok, view, _html} = live(conn, "/resources")
      page = "/resources/finance/pages/overview"
      assert has_element?(view, "#resource-page-link-finance-overview[href='#{page}']")

      {:ok, view, _html} = live(conn, page)
      assert has_element?(view, "h1", "Finance overview")

      assert has_element?(
               view,
               "#resource-page-finance-overview-count-vat-codes [data-count]",
               "2"
             )

      view |> element("#resource-page-finance-overview-country-SE") |> render_click()
      assert_patch(view, page <> "?ui_country=SE")
      assert has_element?(view, "#resource-page-finance-overview-vat-table", "SE25")
      refute has_element?(view, "#resource-page-finance-overview-vat-table", "NO25")
    end

    test "a broadcast reaches the component that subscribed, once per topic", %{
      conn: conn,
      ctx: ctx
    } do
      {:ok, view, _html} = live(conn, "/resources/finance/pages/overview")

      assert has_element?(
               view,
               "#resource-page-finance-overview-count-vat-codes [data-count]",
               "0"
             )

      # The page's component id, as a component's own @myself carries it.
      [cid] =
        view
        |> element("#resource-page-finance-overview")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-phx-component")

      myself = %Phoenix.LiveComponent.CID{cid: String.to_integer(cid)}
      topic = "resource_ui:finance:#{ctx.tenant_id}:changed"
      key = {:package_page, "finance", :overview}

      # Asked twice: one PubSub subscription, one recipient.
      for _ <- 1..2,
          do: send(view.pid, {:alternera_resource_ui, key, {:subscribe, topic, myself}})

      _ = render(view)
      assert %{^topic => recipients} = :sys.get_state(view.pid).socket.assigns.ui_subscriptions
      assert MapSet.size(recipients) == 1

      # The page re-reads in update/2, so the broadcast shows the new code.
      vat!(ctx, "SE25")
      UIHost.broadcast(topic, {"changed", :vat})
      # The broadcast queues a send_update behind it; a render lets it run.
      _ = render(view)

      assert has_element?(
               view,
               "#resource-page-finance-overview-count-vat-codes [data-count]",
               "1"
             )
    end

    test "Run on matching refuses an action that is not on a selection", %{conn: conn, ctx: ctx} do
      vat!(ctx, "SE25")
      {:ok, view, _html} = live(conn, @vat_codes)

      render_hook(view, "run_on_matching", %{"action" => "deactivate"})
      assert_push_event(view, "notification", %{type: "error", message: "No such action"})
      refute has_element?(view, "[id^=alternera-resource-actions-][role=dialog]")
    end

    test "an unknown package page shows the list and says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/resources/finance/pages/nope")
      assert has_element?(view, "#resources-not-found", "There is no page nope in finance")
      assert has_element?(view, "#resource-index")
    end

    test "a declared cell draws its column", %{conn: conn, ctx: ctx} do
      vat!(ctx, "SE25", %{active: false})
      {:ok, view, _html} = live(conn, @vat_codes)
      assert has_element?(view, "#resource-records [data-field=active]", "Inactive")
    end

    test "a component's params join the search in the URL, and stay through a sort", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @vat_codes <> "?q=SE")

      send(
        view.pid,
        {:alternera_resource_ui, {:resource_page, "finance.vat_code"},
         {:put_params, %{"tab" => "b"}}}
      )

      path = assert_patch(view)
      assert path =~ "q=SE"
      assert path =~ "ui_tab=b"

      render_click(view, "sort", %{"field" => "code"})
      path = assert_patch(view)
      assert path =~ "q=SE"
      assert path =~ "ui_tab=b"
    end

    test "a toast from a run that ended after the reader moved on still shows", %{conn: conn} do
      {:ok, view, _html} = live(conn, @vat_codes)

      send(
        view.pid,
        {:alternera_resource_ui, {:resource_page, "finance.currency"},
         {:notify, :success, "Done there"}}
      )

      assert_push_event(view, "notification", %{type: "success", message: "Done there"})
    end

    test "a package's views join Table and Tree, kept in the URL", %{conn: conn, ctx: ctx} do
      vat!(ctx, "SE25")
      vat!(ctx, "NO15", %{rate: 15, country_code: "NO"})
      {:ok, view, _html} = live(conn, @vat_codes <> "?q=SE")

      assert has_element?(view, "#resource-view-toggle-by_country", "By country")
      assert has_element?(view, "#resource-view-toggle-rates", "Rates")

      view |> element("#resource-view-toggle-by_country") |> render_click()
      path = assert_patch(view)
      assert path =~ "view=by_country"
      assert path =~ "q=SE"

      # The view gets what the search matches.
      assert has_element?(view, "#resource-view-by_country-SE [data-code=SE25]")
      refute has_element?(view, "#resource-view-by_country-NO")
      assert has_element?(view, "#resource-view-toggle-by_country[aria-pressed=true]")
      refute has_element?(view, "#resource-records")

      # A view the resource does not declare is the table.
      {:ok, view, _html} = live(conn, @vat_codes <> "?view=nope")
      assert has_element?(view, "#resource-records")
    end

    test "a view that reads its own data is not said to be cut", %{conn: conn, ctx: ctx} do
      [eur, sek] = for code <- ~w(EUR SEK), do: currency!(ctx, code, code)
      today = Date.utc_today()

      # 511 rows, more than the page reads (500), in one bulk insert where a
      # CSV import (a create per row) took half a second.
      rates =
        for days <- 0..510 do
          %{
            rate_date: Date.add(today, -days),
            base_currency_id: eur.id,
            quote_currency_id: sek.id,
            rate: Decimal.new("11.#{rem(days, 90) + 10}"),
            source: "test"
          }
        end

      bulk_create!(ctx, "finance.exchange_rate", rates)

      {:ok, view, _html} = live(conn, "/resources/finance.exchange_rate?view=history")

      assert has_element?(view, ~s|[data-pair="EUR → SEK"]|)
      refute has_element?(view, "#resource-view-truncated")
      # 90 days of rates, read by the view, not the 500 the page handed it.
      assert render(view) =~ "91 rates since #{Date.add(today, -90)}"
    end

    test "the index offers the package's Workbench items", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/resources")

      assert has_element?(
               view,
               "#resource-item-link-finance-converter[data-workbench-open='resource-ui:#{tenant.id}:finance:converter']",
               "Unit converter"
             )
    end

    test "opening a Workbench item before the Workbench is there says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, @units <> "?view=bases")

      send(
        view.pid,
        {:alternera_resource_ui, {:resource_page, "finance.unit_of_measure"},
         {:open, {:workbench, :converter, "KG"}}}
      )

      assert_push_event(view, "notification", %{
        type: "error",
        message: "The Workbench is not open yet; reload the page and try again"
      })
    end

    test "a cell that raises shows the generated text instead, logged" do
      cell = %{value: nil, record: %{}, field: :rate, ctx: nil}
      # The test config logs nothing; this module's errors are what is checked.
      Logger.put_module_level(ResourcesLive, :error)
      on_exit(fn -> Logger.delete_module_level(ResourcesLive) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :error = ResourcesLive.render_cell(__MODULE__.RaisingCell, cell)
        end)

      assert log =~ "RaisingCell"
      assert {:ok, html} = ResourcesLive.render_cell(__MODULE__.PlainCell, cell)
      assert Phoenix.HTML.safe_to_string(html) =~ "rate"
    end

    test "a panel mounts in a row only once the row is open", %{conn: conn, ctx: ctx} do
      unit = Registry.get("finance.unit_of_measure")
      {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram"})

      {:ok, kg} =
        Records.create(unit, ctx, %{
          code: "KG",
          name: "Kilogram",
          base_unit_id: g.id,
          factor: 1000
        })

      {:ok, view, _html} = live(conn, @units)

      refute has_element?(view, "#resource-panel-conversions-#{kg.id}")
      render_click(view, "toggle_expand", %{"id" => kg.id})
      assert has_element?(view, "#resource-panel-conversions-#{kg.id}", "1 KG = 1000 G")
    end

    test "an open row shows the record's actions as buttons", %{conn: conn, ctx: ctx} do
      unit = Registry.get("finance.unit_of_measure")
      {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram"})
      {:ok, view, _html} = live(conn, @units)

      refute has_element?(view, "#record-details-actions-#{g.id}")
      render_click(view, "toggle_expand", %{"id" => g.id})
      assert has_element?(view, "#record-details-edit-#{g.id}", "Edit")
      assert has_element?(view, "#record-details-history-#{g.id}", "History")
      assert has_element?(view, "#record-details-delete-#{g.id}[data-confirm]", "Delete")

      # The same event as the row's pencil.
      view |> element("#record-details-edit-#{g.id}") |> render_click()
      assert has_element?(view, "#record-form")
    end

    test "a viewer gets read-only actions only, and a forged run is refused", %{
      tenant: tenant,
      ctx: ctx
    } do
      vat = vat!(ctx, "SE25")
      viewer = create_user(%{})
      create_membership(viewer, tenant, "log_viewer")

      viewer =
        Ash.update!(viewer, %{current_tenant_id: tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

      conn = log_in_user(build_conn(), viewer)
      {:ok, view, _html} = live(conn, @vat_codes)
      refute has_element?(view, "#resource-export")
      refute has_element?(view, "#record-details-ui-deactivate-#{vat.id}")
      refute has_element?(view, "#resource-run-matching-activate")

      runner =
        "#alternera-resource-actions-#{:erlang.phash2({:resource_page, "finance.vat_code"})}"

      view
      |> with_target(runner)
      |> render_click("run", %{"action" => "deactivate", "record" => vat.id})

      assert_push_event(view, "notification", %{
        type: "error",
        message: "Only a tenant administrator may run Deactivate"
      })

      assert Records.get(Registry.get("finance.vat_code"), ctx, {:id, vat.id})
             |> elem(1)
             |> Map.get(:active)

      {:ok, view, _html} = live(conn, @units)
      assert has_element?(view, "button[phx-value-action=convert]")
    end
  end

  describe "a member who is not an administrator" do
    setup %{tenant: tenant, ctx: ctx} do
      viewer = create_user(%{})
      create_membership(viewer, tenant, "log_viewer")

      viewer =
        Ash.update!(viewer, %{current_tenant_id: tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

      %{viewer: viewer, sek: currency!(ctx, "SEK", "Krona")}
    end

    test "reads the records without write controls", %{viewer: viewer, sek: sek} do
      {:ok, view, _html} = live(log_in_user(build_conn(), viewer), @currencies)

      assert codes(view) == ["SEK"]
      assert has_element?(view, "#record-details-history-#{sek.id}")
      refute has_element?(view, "#resource-export")
      refute has_element?(view, "#resource-new-record")
      refute has_element?(view, "#resource-import")
      refute has_element?(view, "#record-edit-#{sek.id}")
      refute has_element?(view, "#record-details-delete-#{sek.id}")

      view |> element("#record-details-history-#{sek.id}") |> render_click()
      assert has_element?(view, "#history-modal")
      refute has_element?(view, "[id^=version-restore-]")
    end

    test "a forged write event is refused", %{
      viewer: viewer,
      sek: sek,
      ctx: ctx,
      currency: currency
    } do
      {:ok, view, _html} = live(log_in_user(build_conn(), viewer), @currencies)

      render_hook(view, "delete_record", %{"id" => sek.id})
      render_hook(view, "new_record", %{})

      refute has_element?(view, "#record-form")
      assert {:ok, _} = Records.get(currency, ctx, {:id, sek.id})
      refute ResourcesLive.can_write?(viewer, ctx.tenant_id)
      assert ResourcesLive.can_write?(ctx.actor, ctx.tenant_id)
    end
  end

  describe "without the licence" do
    setup %{ctx: ctx} do
      sek = currency!(ctx, "SEK", "Krona")
      features = Map.new(Licensing.configured_features())
      Licensing.put_test_override(:features, Map.put(features, :resources, false))
      %{sek: sek}
    end

    test "the page shows the gate and no records, and refuses events", %{
      conn: conn,
      sek: sek,
      ctx: ctx,
      currency: currency
    } do
      {:ok, view, _html} = live(conn, "/resources")
      assert has_element?(view, "#resources-unlicensed")
      refute has_element?(view, "#resource-index")
      refute has_element?(view, "a[href^='/resources'][data-shortcut]")

      {:ok, view, _html} = live(conn, @currencies)
      assert has_element?(view, "#resources-unlicensed")
      refute has_element?(view, "#resource-records")

      render_hook(view, "delete_record", %{"id" => sek.id})
      assert {:ok, _} = Records.get(currency, %{ctx | actor: %{system: true}}, {:id, sek.id})
    end
  end

  test "the navigation shows Resources while licensed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/resources")
    assert has_element?(view, "header a[data-shortcut='G R'][href^='/resources']")
  end

  defmodule RaisingCell do
    @moduledoc false
    use Phoenix.Component
    # Raises on a template expression, the way a nil value would.
    def render(assigns), do: ~H"<span>{Decimal.round(@value, 2)}</span>"
  end

  defmodule PlainCell do
    @moduledoc false
    use Phoenix.Component
    def render(assigns), do: ~H"<span>{@field}</span>"
  end
end
