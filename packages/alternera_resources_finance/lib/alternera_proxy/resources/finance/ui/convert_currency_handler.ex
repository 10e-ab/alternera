defmodule AlterneraProxy.Resources.Finance.UI.ConvertCurrencyHandler do
  @moduledoc """
  The exchange rates' **Convert** button: runs `ExchangeRate.convert` with the
  viewer's tenant and actor and says the result in words, with the rate
  and the day it is from.
  """

  use AlterneraProxy.Resource.UI, :handler

  require Logger

  alias AlterneraProxy.Resources.Finance.Convert
  alias AlterneraProxy.Resources.Finance.ExchangeRate

  @impl true
  def handle_action(:convert, :resource, input, ctx) do
    ExchangeRate
    |> Ash.ActionInput.for_action(:convert, input, UI.opts(ctx))
    |> Ash.run_action()
    |> case do
      {:ok, converted} ->
        {:ok, describe(converted)}

      {:error, error} ->
        Logger.warning("Currency convert of #{inspect(input)} failed: #{inspect(error)}")
        {:error, Convert.message(error)}
    end
  end

  @doc "A conversion in words: `100 SEK = 8.75 EUR (rate 0.0875 on 2026-11-26)`."
  @spec describe(map()) :: String.t()
  def describe(%{amount: amount, from: from, to: to, result: result} = converted) do
    via = if converted.via, do: ", via #{converted.via}", else: ""

    "#{Convert.show(amount)} #{from} = #{Convert.show(result)} #{to} " <>
      "(rate #{Convert.show(Decimal.round(converted.rate, 6))} on #{converted.rate_date}#{via})"
  end
end
