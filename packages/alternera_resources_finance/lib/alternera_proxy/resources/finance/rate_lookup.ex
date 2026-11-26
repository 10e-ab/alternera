defmodule AlterneraProxy.Resources.Finance.RateLookup do
  @moduledoc """
  The exchange rates' calculations, generic actions of
  `Finance.ExchangeRate` that read as the caller and change nothing. The
  REST API serves each as `GET …/exchange_rate/<action>?…` and MCP as the
  calculation of that name of `finance.exchange_rate`:

  * `convert`: an amount in one currency, in another, at the rate on
    `date` (today when not given). The result is rounded half up to the
    `to` currency's decimals.
  * `rate`: the rate from one currency to another on `date`, today's when
    not given, for a price on an older day.
  * `history`: the pair's rate on every day of a period that has one
    (`since` to `until`, the last 90 days by default, at most
    #{3_660} days), oldest first.

  A day's rate is the newest one on or before it, found one of three ways,
  the newest day winning and, on the same day, the first of them:

  1. a rate from `from` to `to`;
  2. a rate from `to` to `from`, inverted;
  3. a cross rate through a base both are quoted against on the same day
     (EUR→SEK and EUR→USD give SEK→USD), the way a feed of one base's
     rates is used for every pair. It is looked for among the newest
     200 rates quoting either currency on or before the day
     (`@cross_window`): a daily feed's 100 days. When one currency has
     many newer quotes the other lacks (quoted against several bases, or
     the other's feed stopped), an older day that has both is past the
     window and the cross rate is not found.

  `history` lists only the days that have a rate of one of those kinds,
  with no carrying forward. Every rate is answered to 10 decimals (a
  result is computed from the whole rate), with `rate_date` its day and
  `via` the base of a cross rate.
  """

  use Ash.Resource.Actions.Implementation

  require Ash.Query
  require Logger

  alias AlterneraProxy.Resources.Finance.Currency
  alias AlterneraProxy.Resources.Finance.ExchangeRate
  alias Ash.Error.Action.InvalidArgument

  # How many of the newest quotes of the two currencies a cross rate is
  # looked for in: a day's rates against one base are two of them, so a
  # daily feed reaches 100 days back. A day with both beyond it is not
  # found (see the moduledoc); a bounded read keeps each lookup cheap.
  @cross_window 200

  # An inverted or cross rate divides, so it has as many digits as the
  # division gave; the answer shows it to this many decimals. The result
  # is computed from the whole rate.
  @rate_decimals 10

  # The longest period `history` answers, and the most quotes it reads.
  @max_days 3_660
  @max_quotes 50_000
  @default_days 90

  @impl true
  def run(input, _opts, context) do
    args = input.arguments
    opts = Ash.Context.to_opts(context)

    with {:ok, from} <- currency(opts, args.from, :from),
         {:ok, to} <- currency(opts, args.to, :to) do
      answer(input.action.name, args, opts, from, to)
    end
  end

  defp answer(:convert, args, opts, from, to) do
    with {:ok, found} <- rate(opts, from, to, args[:date] || Date.utc_today()) do
      {:ok,
       %{
         amount: args.amount,
         from: from.code,
         to: to.code,
         result: args.amount |> Decimal.mult(found.rate) |> Decimal.round(to.decimals, :half_up),
         rate: shown_rate(found.rate),
         rate_date: found.date,
         via: found.via
       }}
    end
  end

  defp answer(:rate, args, opts, from, to) do
    with {:ok, found} <- rate(opts, from, to, args[:date] || Date.utc_today()) do
      {:ok,
       %{
         from: from.code,
         to: to.code,
         rate: shown_rate(found.rate),
         rate_date: found.date,
         via: found.via
       }}
    end
  end

  defp answer(:history, args, opts, from, to) do
    until = args[:until] || Date.utc_today()
    since = args[:since] || Date.add(until, -@default_days)

    with :ok <- period(since, until),
         {:ok, days} <- days(opts, from, to, since, until) do
      {:ok,
       %{
         from: from.code,
         to: to.code,
         since: since,
         until: until,
         rates: Enum.map(days, &%{rate_date: &1.date, rate: shown_rate(&1.rate), via: &1.via})
       }}
    end
  end

  defp period(since, until) do
    cond do
      Date.compare(since, until) == :gt ->
        {:error, invalid(:since, "since (#{since}) is after until (#{until})")}

      Date.diff(until, since) > @max_days ->
        {:error, invalid(:since, "a period of at most #{@max_days} days")}

      true ->
        :ok
    end
  end

  # Every day of the period with a rate: one read of the quotes of either
  # currency in the period gives the direct, inverted and cross rates. A
  # currency against itself is 1 on every day it has a rate, as base or as
  # quote (an EUR-based feed's EUR is only ever the base).
  defp days(opts, %{id: id}, %{id: id}, since, until) do
    with {:ok, quotes} <- quotes(opts, [id], since, until, :either) do
      {:ok,
       quotes
       |> Enum.map(& &1.rate_date)
       |> Enum.uniq()
       |> Enum.sort(Date)
       |> Enum.map(&%{rate: Decimal.new(1), date: &1, via: nil})}
    end
  end

  defp days(opts, from, to, since, until) do
    with {:ok, quotes} <- quotes(opts, [from.id, to.id], since, until) do
      {:ok,
       quotes
       |> Enum.group_by(& &1.rate_date)
       |> Enum.sort_by(&elem(&1, 0), Date)
       |> Enum.flat_map(fn {day, day_quotes} ->
         case day_rate(day_quotes, from, to, day) do
           nil -> []
           found -> [found]
         end
       end)}
    end
  end

  defp quotes(opts, currency_ids, since, until, side \\ :quote) do
    ExchangeRate
    |> then(fn query ->
      case side do
        :quote ->
          Ash.Query.filter(query, quote_currency_id in ^currency_ids)

        :either ->
          Ash.Query.filter(
            query,
            quote_currency_id in ^currency_ids or base_currency_id in ^currency_ids
          )
      end
    end)
    |> Ash.Query.filter(rate_date >= ^since and rate_date <= ^until)
    |> Ash.Query.load(:base_currency)
    |> Ash.Query.limit(@max_quotes + 1)
    |> Ash.read(opts)
    |> case do
      {:ok, quotes} when length(quotes) > @max_quotes ->
        {:error, invalid(:since, "more than #{@max_quotes} rates in the period; shorten it")}

      {:ok, quotes} ->
        {:ok, quotes}

      {:error, error} ->
        logged("reading rates from #{since} to #{until}", error)
    end
  end

  # A day's direct rate, else its inverted one, else a cross rate.
  defp day_rate(quotes, from, to, day) do
    direct =
      Enum.find(quotes, &(&1.base_currency_id == from.id and &1.quote_currency_id == to.id))

    inverse =
      Enum.find(quotes, &(&1.base_currency_id == to.id and &1.quote_currency_id == from.id))

    cond do
      direct -> %{rate: direct.rate, date: day, via: nil}
      inverse -> %{rate: invert(inverse.rate), date: day, via: nil}
      true -> cross_on_day(quotes, from, to, day)
    end
  end

  defp cross_on_day(quotes, from, to, day) do
    quotes
    |> Enum.group_by(& &1.base_currency_id)
    |> Enum.find_value(fn {_base, base_quotes} ->
      with %{} = to_base <- Enum.find(base_quotes, &(&1.quote_currency_id == from.id)),
           %{} = to_quote <- Enum.find(base_quotes, &(&1.quote_currency_id == to.id)) do
        %{
          rate: Decimal.div(to_quote.rate, to_base.rate),
          date: day,
          via: to_base.base_currency.code
        }
      else
        _ -> nil
      end
    end)
  end

  defp currency(opts, code, field) do
    code = code |> String.trim() |> String.upcase()

    Currency
    |> Ash.Query.filter(code == ^code)
    |> Ash.read_one(opts)
    |> case do
      {:ok, nil} -> {:error, invalid(field, "there is no currency #{code}")}
      {:ok, currency} -> {:ok, currency}
      {:error, error} -> logged("reading currency #{code}", error)
    end
  end

  defp rate(_opts, %{id: id}, %{id: id}, date),
    do: {:ok, %{rate: Decimal.new(1), date: date, via: nil}}

  defp rate(opts, from, to, date) do
    with {:ok, direct} <- newest(opts, from, to, date),
         {:ok, inverse} <- newest(opts, to, from, date),
         {:ok, cross} <- cross(opts, from, to, date) do
      candidates =
        [
          direct && %{rate: direct.rate, date: direct.rate_date, via: nil},
          inverse && %{rate: invert(inverse.rate), date: inverse.rate_date, via: nil},
          cross
        ]
        |> Enum.reject(&is_nil/1)

      case candidates do
        [] ->
          {:error,
           invalid(
             :to,
             "there is no exchange rate between #{from.code} and #{to.code} on or before #{date} " <>
               "(a cross rate is looked for among the newest #{@cross_window} rates " <>
               "quoting either currency)"
           )}

        # The newest day; `max_by` keeps the first of equal days.
        found ->
          {:ok, Enum.max_by(found, & &1.date, Date)}
      end
    end
  end

  defp newest(opts, base, quote_currency, date) do
    ExchangeRate
    |> Ash.Query.filter(
      base_currency_id == ^base.id and quote_currency_id == ^quote_currency.id and
        rate_date <= ^date
    )
    |> Ash.Query.sort(rate_date: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(opts)
    |> case do
      {:ok, found} -> {:ok, found}
      {:error, error} -> logged("reading #{base.code}→#{quote_currency.code}", error)
    end
  end

  defp cross(opts, from, to, date) do
    ExchangeRate
    |> Ash.Query.filter(quote_currency_id in ^[from.id, to.id] and rate_date <= ^date)
    |> Ash.Query.sort(rate_date: :desc)
    |> Ash.Query.limit(@cross_window)
    |> Ash.Query.load(:base_currency)
    |> Ash.read(opts)
    |> case do
      {:ok, rates} ->
        {:ok,
         rates
         |> Enum.group_by(&{&1.rate_date, &1.base_currency_id})
         |> Enum.flat_map(fn {{day, _base}, day_rates} ->
           with %{} = to_base <- Enum.find(day_rates, &(&1.quote_currency_id == from.id)),
                %{} = to_quote <- Enum.find(day_rates, &(&1.quote_currency_id == to.id)) do
             [
               %{
                 rate: Decimal.div(to_quote.rate, to_base.rate),
                 date: day,
                 via: to_base.base_currency.code
               }
             ]
           else
             _ -> []
           end
         end)
         |> Enum.max_by(& &1.date, Date, fn -> nil end)}

      {:error, error} ->
        logged("reading cross rates for #{from.code}→#{to.code}", error)
    end
  end

  # Only a rate with more decimals is cut: a stored 157.58 stays as it is
  # (normalising would write 160 as 1.6E+2 in JSON).
  defp shown_rate(%Decimal{exp: exp} = rate) when exp < -@rate_decimals,
    do: rate |> Decimal.round(@rate_decimals) |> trim_zeros()

  defp shown_rate(rate), do: rate

  defp trim_zeros(%Decimal{coef: coef, exp: exp} = rate)
       when exp < 0 and rem(coef, 10) == 0 and coef != 0,
       do: trim_zeros(%{rate | coef: div(coef, 10), exp: exp + 1})

  defp trim_zeros(rate), do: rate

  defp invert(rate), do: Decimal.div(Decimal.new(1), rate)

  defp invalid(field, message),
    do: InvalidArgument.exception(field: field, message: message)

  defp logged(what, error) do
    Logger.warning("Exchange rate lookup: #{what} failed: #{inspect(error)}")
    {:error, error}
  end
end
