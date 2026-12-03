defmodule Alternera.Resources.Finance do
  @moduledoc """
  The finance reference data package: currencies, units of measure and VAT
  codes.
  """
  use Alternera.Resource.Domain, id: "finance", docs: "../../../docs/user.md"

  resources do
    resource Alternera.Resources.Finance.Currency
    resource Alternera.Resources.Finance.ExchangeRate
    resource Alternera.Resources.Finance.UnitOfMeasure
    resource Alternera.Resources.Finance.VatCode
  end

  # The package's own page, listed under it on the Resources page.
  alternera_ui do
    page(:overview, "Finance overview", Alternera.Resources.Finance.UI.OverviewPage,
      description: "How many records each resource holds, and the VAT codes of a country."
    )

    workbench_item(
      :converter,
      "Unit converter",
      Alternera.Resources.Finance.UI.ConverterItem,
      description:
        "An amount in one unit, in every other unit of its base unit, kept open beside any page."
    )
  end
end
