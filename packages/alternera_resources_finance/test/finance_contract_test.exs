defmodule AlterneraProxy.Resources.FinanceContractTest do
  use AlterneraProxy.Resource.Test.Contract

  resource_package_contract AlterneraProxy.Resources.Finance,
    samples: %{
      AlterneraProxy.Resources.Finance.Currency => %{code: "SEK"},
      AlterneraProxy.Resources.Finance.VatCode => %{
        code: "SE25",
        country_code: "SE",
        rate: Decimal.new("25")
      }
    }
end
