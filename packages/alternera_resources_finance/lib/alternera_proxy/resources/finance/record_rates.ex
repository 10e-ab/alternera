defmodule AlterneraProxy.Resources.Finance.RecordRates do
  @moduledoc """
  `ExchangeRate.record_rates`: one day's rates against one base currency,
  each stored as the pair's record for the day (created, or updated when
  the day already has one), as the caller and in the caller's tenant.

  The whole call is one transaction: a rate the resource refuses (zero,
  not a number) fails the call and stores none of the day's rates, so a
  feed that sent nonsense leaves the previous day as the newest. A quote
  code with no currency record is skipped and named, since a feed quotes
  more currencies than a tenant keeps.
  """

  use Ash.Resource.Actions.Implementation

  require Ash.Query
  require Logger

  alias AlterneraProxy.Resource.Repo
  alias AlterneraProxy.Resources.Finance.Currency
  alias AlterneraProxy.Resources.Finance.ExchangeRate
  alias Ash.Error.Action.InvalidArgument

  @impl true
  def run(input, _opts, context) do
    %{base: base, date: date, rates: rates} = input.arguments
    source = input.arguments[:source]
    opts = Ash.Context.to_opts(context)
    base = normalise(base)

    normalised = Enum.map(rates, fn {code, rate} -> {normalise(code), rate} end)

    with :ok <- distinct_codes(normalised),
         {:ok, currencies} <- currencies(opts),
         {:ok, base_currency} <- fetch_base(currencies, base) do
      {known, skipped} =
        normalised
        |> Enum.reject(fn {code, _rate} -> code == base end)
        |> Enum.split_with(fn {code, _rate} -> Map.has_key?(currencies, code) end)

      transaction(fn ->
        Enum.each(known, fn {code, rate} ->
          store(base_currency, Map.fetch!(currencies, code), date, rate, source, opts)
        end)
      end)
      |> case do
        :ok ->
          {:ok,
           %{
             date: date,
             base: base,
             stored: length(known),
             skipped: Enum.map(skipped, &elem(&1, 0)) |> Enum.sort()
           }}

        {:error, error} ->
          Logger.warning("record_rates for #{base} on #{date} failed: #{inspect(error)}")
          {:error, error}
      end
    end
  end

  # Codes are read in capitals, so "usd" and "USD" are one currency: a
  # map with both would store one of them and count two.
  defp distinct_codes(normalised) do
    case normalised |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.filter(&(elem(&1, 1) > 1)) do
      [] ->
        :ok

      twice ->
        codes = twice |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.join(", ")

        {:error,
         InvalidArgument.exception(
           field: :rates,
           message: "rates names #{codes} more than once (codes are read in capitals)"
         )}
    end
  end

  defp normalise(code), do: code |> to_string() |> String.trim() |> String.upcase()

  defp currencies(opts) do
    case Ash.read(Currency, opts) do
      {:ok, list} ->
        {:ok, Map.new(list, &{&1.code, &1})}

      {:error, error} ->
        Logger.warning("record_rates could not read the currencies: #{inspect(error)}")
        {:error, error}
    end
  end

  defp fetch_base(currencies, base) do
    case Map.fetch(currencies, base) do
      {:ok, currency} ->
        {:ok, currency}

      :error ->
        {:error,
         InvalidArgument.exception(
           field: :base,
           message: "there is no currency #{base}"
         )}
    end
  end

  defp transaction(fun) do
    case Repo.transaction(fn -> fun.() end) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  # Raises on a refusal, which rolls the transaction back.
  defp store(base, quote_currency, date, rate, source, opts) do
    existing =
      ExchangeRate
      |> Ash.Query.filter(
        base_currency_id == ^base.id and quote_currency_id == ^quote_currency.id and
          rate_date == ^date
      )
      |> Ash.read_one!(opts)

    params = %{rate: rate, source: source}
    # Each write's own after-transaction work runs inside this call's
    # transaction, which is what the call wants: all of the day or none.
    quiet = %{warn_on_transaction_hooks?: false}

    case existing do
      nil ->
        ExchangeRate
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(params, %{
            rate_date: date,
            base_currency_id: base.id,
            quote_currency_id: quote_currency.id
          }),
          opts
        )
        |> Ash.Changeset.set_context(quiet)
        |> Ash.create!()

      record ->
        record
        |> Ash.Changeset.for_update(:update, params, opts)
        |> Ash.Changeset.set_context(quiet)
        |> Ash.update!()
    end
  end
end
