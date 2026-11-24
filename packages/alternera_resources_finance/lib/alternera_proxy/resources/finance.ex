defmodule AlterneraProxy.Resources.Finance do
  @moduledoc """
  The finance reference data package: currencies, units of measure and VAT
  codes.
  """
  use AlterneraProxy.Resource.Domain, id: "finance", docs: "../../../docs/user.md"

  resources do
    resource AlterneraProxy.Resources.Finance.Currency
    resource AlterneraProxy.Resources.Finance.UnitOfMeasure
    resource AlterneraProxy.Resources.Finance.VatCode
  end
end
