defmodule AlterneraProxy.Resources.FinanceContractTest do
  use AlterneraProxy.Resource.Test.Contract
  use AlterneraProxy.Resource.UI.Test

  resource_package_contract AlterneraProxy.Resources.Finance,
    samples: %{
      # An exchange rate needs two currencies, so each gets a code of its own.
      AlterneraProxy.Resources.Finance.Currency => &__MODULE__.currency_sample/0,
      AlterneraProxy.Resources.Finance.VatCode => %{
        code: "SE25",
        country_code: "SE",
        rate: Decimal.new("25")
      }
    }

  resource_ui_contract AlterneraProxy.Resources.Finance

  @doc false
  def currency_sample do
    n = System.unique_integer([:positive])
    letters = for i <- [2, 1, 0], do: ?A + rem(div(n, Integer.pow(26, i)), 26)
    %{code: List.to_string(letters)}
  end
end
