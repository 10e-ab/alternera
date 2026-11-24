defmodule AlterneraProxy.Resources.FinanceContractTest do
  use AlterneraProxy.Resource.Test.Contract
  use AlterneraProxy.Resource.UI.Test

  resource_package_contract AlterneraProxy.Resources.Finance,
    samples: %{
      AlterneraProxy.Resources.Finance.Currency => %{code: "SEK"},
      AlterneraProxy.Resources.Finance.VatCode => %{
        code: "SE25",
        country_code: "SE",
        rate: Decimal.new("25")
      }
    }

  resource_ui_contract AlterneraProxy.Resources.Finance
end
