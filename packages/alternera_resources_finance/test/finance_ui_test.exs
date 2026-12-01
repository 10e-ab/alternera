defmodule AlterneraProxy.Resources.FinanceUITest do
  @moduledoc """
  The finance package's own UI: Deactivate/Activate on VAT codes, Convert on
  units, the panel and cell, the Overview page, the three views and the Unit
  converter (a Workbench item).
  """

  use ExUnit.Case, async: true
  use AlterneraProxy.Resource.UI.Test

  alias AlterneraProxy.Resource.Test, as: ResourceTest
  alias AlterneraProxy.Resource.Test.Host
  alias AlterneraProxy.Resource.UI
  alias AlterneraProxy.Resources.Finance.UnitOfMeasure
  alias AlterneraProxy.Resources.Finance.VatCode

  setup context do
    :ok = ResourceTest.checkout(context)
    tenant = ResourceTest.create_tenant!()
    {:ok, tenant: tenant, actor: Host.actor([tenant])}
  end

  test "Deactivate and Activate a VAT code", %{tenant: tenant, actor: actor} do
    ctx = ui_ctx(tenant, actor, resource: VatCode)

    vat =
      VatCode
      |> Ash.Changeset.for_create(:create, %{code: "SE25", rate: 25, country_code: "SE"}, UI.opts(ctx))
      |> Ash.create!()

    assert vat.active
    assert %{status: :ok} = run_ui_action(VatCode, :deactivate, {:record, vat}, ctx)
    vat = Ash.get!(VatCode, vat.id, UI.opts(ctx))
    refute vat.active
    refute VatCode.active?(vat, ctx)

    assert %{status: :ok} = run_ui_action(VatCode, :activate, {:selection, [vat]}, ctx)
    assert Ash.get!(VatCode, vat.id, UI.opts(ctx)).active
  end

  test "Convert between units of one base", %{tenant: tenant, actor: actor} do
    ctx = ui_ctx(tenant, actor, resource: UnitOfMeasure)
    create = &Ash.create!(Ash.Changeset.for_create(UnitOfMeasure, :create, &1, UI.opts(ctx)))
    g = create.(%{code: "G", name: "Gram"})
    create.(%{code: "KG", name: "Kilogram", base_unit_id: g.id, factor: 1000})
    create.(%{code: "L", name: "Litre"})

    assert %{status: :ok, message: "2.5 KG = 2500 G"} =
             run_ui_action(UnitOfMeasure, :convert, :resource, %{amount: Decimal.new("2.5"), from: "kg", to: "G"}, ctx)

    assert %{status: :error, message: "KG and L have different base units"} =
             run_ui_action(UnitOfMeasure, :convert, :resource, %{amount: Decimal.new(1), from: "KG", to: "L"}, ctx)

    assert %{status: :error, message: "There is no unit T"} =
             run_ui_action(UnitOfMeasure, :convert, :resource, %{amount: Decimal.new(1), from: "T", to: "G"}, ctx)

    # A factor of 0 is allowed; nothing converts into it.
    create.(%{code: "Z", name: "Zero", base_unit_id: g.id, factor: 0})

    assert %{status: :error, message: "Z has a factor of 0; nothing converts into it"} =
             run_ui_action(UnitOfMeasure, :convert, :resource, %{amount: Decimal.new(1), from: "G", to: "Z"}, ctx)
  end

  test "the Conversions panel and the Active cell", %{tenant: tenant, actor: actor} do
    ctx = ui_ctx(tenant, actor, resource: UnitOfMeasure)
    create = &Ash.create!(Ash.Changeset.for_create(UnitOfMeasure, :create, &1, UI.opts(ctx)))
    g = create.(%{code: "G", name: "Gram"})
    kg = create.(%{code: "KG", name: "Kilogram", base_unit_id: g.id, factor: 1000})
    # A unit with a factor of 0 is left out, not divided by.
    create.(%{code: "Z", name: "Zero", base_unit_id: g.id, factor: 0})

    html =
      render_component(AlterneraProxy.Resources.Finance.UI.ConversionsPanel,
        id: "p",
        record: kg,
        ctx: ctx
      )

    assert html =~ "1 KG = 1000 G"
    refute html =~ "Z"

    assert render_component(&AlterneraProxy.Resources.Finance.UI.ActiveCell.render/1,
             value: false,
             record: nil,
             field: :active,
             ctx: ctx
           ) =~ "Inactive"
  end

  test "the Overview page counts and picks a country", %{tenant: tenant, actor: actor} do
    ctx = ui_ctx(tenant, actor, package: "finance")

    for {code, country} <- [{"SE25", "SE"}, {"NO25", "NO"}] do
      VatCode
      |> Ash.Changeset.for_create(:create, %{code: code, rate: 25, country_code: country}, UI.opts(ctx))
      |> Ash.create!()
    end

    {:ok, view, _html} = live_ui(AlterneraProxy.Resources.Finance.UI.OverviewPage, ctx)
    assert has_element?(view, "#subject-count-vat-codes [data-count]", "2")
    # Every resource of the package is counted, exchange rates included.
    assert has_element?(view, "#subject-count-exchange-rates [data-count]", "0")
    assert has_element?(view, "#subject-vat-table", "NO25")

    view |> element("#subject-country-SE") |> render_click()
    assert_receive {:resource_ui, {:put_params, %{"country" => "SE"}}}
    assert has_element?(view, "#subject-vat-table", "SE25")
    refute has_element?(view, "#subject-vat-table", "NO25")
  end

  describe "views" do
    setup %{tenant: tenant, actor: actor} do
      ctx = ui_ctx(tenant, actor, resource: VatCode)

      codes =
        for {code, rate, country, active} <- [
              {"SE25", 25, "SE", true},
              {"SE12", 12, "SE", false},
              {"NO15", 15, "NO", true}
            ] do
          VatCode
          |> Ash.Changeset.for_create(
            :create,
            %{code: code, rate: rate, country_code: country, active: active},
            UI.opts(ctx)
          )
          |> Ash.create!()
        end

      {:ok, ctx: ctx, codes: codes}
    end

    test "By country draws a card per country, highest rate first", %{ctx: ctx, codes: codes} do
      html =
        render_component(AlterneraProxy.Resources.Finance.UI.ByCountryView,
          id: "v",
          records: codes,
          count: 3,
          truncated?: false,
          ctx: ctx
        )

      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("#v-SE [data-code]") |> Enum.map(&LazyHTML.attribute(&1, "data-code")) == [["SE25"], ["SE12"]]
      assert doc |> LazyHTML.query("#v-NO [data-code]") |> Enum.count() == 1
      assert html =~ "Inactive"
    end

    test "Rates draws a bar per code, against the highest rate", %{ctx: ctx, codes: codes} do
      html =
        render_component(AlterneraProxy.Resources.Finance.UI.RatesView,
          id: "r",
          records: codes,
          count: 3,
          truncated?: false,
          ctx: ctx
        )

      assert html =~ ~s(style="width: 100.0%")
      assert html =~ ~s(style="width: 48.0%")
      assert html =~ "inactive"
    end
  end

  describe "the Unit converter and the By base unit view" do
    setup %{tenant: tenant, actor: actor} do
      ctx = ui_ctx(tenant, actor, resource: UnitOfMeasure)
      create = &Ash.create!(Ash.Changeset.for_create(UnitOfMeasure, :create, &1, UI.opts(ctx)))
      g = create.(%{code: "G", name: "Gram"})
      kg = create.(%{code: "KG", name: "Kilogram", base_unit_id: g.id, factor: 1000})
      l = create.(%{code: "L", name: "Litre"})
      {:ok, ctx: ctx, units: [g, kg, l]}
    end

    test "By base unit groups the units, and Convert opens the converter in the Workbench", %{
      ctx: ctx,
      units: units
    } do
      {:ok, view, _html} =
        live_ui(AlterneraProxy.Resources.Finance.UI.BaseUnitsView, ctx,
          assigns: %{records: units, count: 3, truncated?: false}
        )

      assert has_element?(view, "[data-unit=KG]", "= 1000 G")
      view |> element("#subject-convert-KG") |> render_click()
      assert_receive {:resource_ui, {:open, {:workbench, :converter, "KG"}}}
    end

    test "a result shows at most twelve significant digits, never fewer whole ones" do
      alias AlterneraProxy.Resources.Finance.Convert

      # 1 G in pounds: 1 / 453.59237 runs to 28 digits.
      assert Convert.show_result(Decimal.div(1, Decimal.new("453.59237"))) == "0.00220462262185"
      assert Convert.show_result(Decimal.new("2500.000")) == "2500"
      assert Convert.show_result(Decimal.new("12345678901.23456")) == "12345678901.2"
      assert Convert.show_result(Decimal.new("-98765432109876.54")) == "-98765432109877"
      # An amount is shown as it is, cents and all.
      assert Convert.show(Decimal.new("12345678901.23")) == "12345678901.23"
    end

    test "the converter starts on the unit it was opened on and keeps what is picked", %{ctx: ctx} do
      ctx = %{ctx | resource: nil, package_id: "finance"}

      {:ok, view, _html} =
        live_ui(AlterneraProxy.Resources.Finance.UI.ConverterItem, ctx, arg: "kg")

      assert has_element?(view, "#harness-title", "Convert · KG")
      assert has_element?(view, "#subject-converter-results [data-unit=G]", "1000")
      refute has_element?(view, "#subject-converter-results [data-unit=L]")

      view
      |> element("#subject-converter-form")
      |> render_change(%{"from" => "G", "amount" => "2500"})

      assert_receive {:resource_ui, {:put_params, %{"from" => "G", "amount" => "2500"}}}
      assert has_element?(view, "#subject-converter-results [data-unit=KG]", "2.5")

      view
      |> element("#subject-converter-form")
      |> render_change(%{"from" => "G", "amount" => "many"})

      assert has_element?(view, "#subject", "many is not a number")
    end
  end
end
