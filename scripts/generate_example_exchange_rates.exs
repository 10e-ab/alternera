# Writes the finance package's example exchange rates: a year of weekday
# rates of EUR against USD, SEK, GBP, NOK and JPY, as a CSV the Resources
# page imports (Exchange rates → Import). Made-up numbers: a seeded random
# walk around plausible levels, the same file every run.
#
#   elixir scripts/generate_example_exchange_rates.exs [last day, default yesterday]

last =
  case System.argv() do
    [day] -> Date.from_iso8601!(day)
    [] -> Date.add(Date.utc_today(), -1)
  end

first = Date.add(last, -364)

# Level, daily volatility, decimals kept.
pairs = [
  {"USD", 1.08, 0.0045, 4},
  {"SEK", 11.40, 0.0040, 4},
  {"GBP", 0.86, 0.0035, 5},
  {"NOK", 11.70, 0.0045, 4},
  {"JPY", 162.0, 0.0055, 2}
]

:rand.seed(:exsss, {2026, 11, 26})

days = Date.range(first, last) |> Enum.filter(&(Date.day_of_week(&1) <= 5))

normal = fn ->
  # Box–Muller
  u1 = :rand.uniform()
  u2 = :rand.uniform()
  :math.sqrt(-2 * :math.log(u1)) * :math.cos(2 * :math.pi() * u2)
end

rows =
  for {code, level, vol, decimals} <- pairs, reduce: [] do
    acc ->
      {walked, _} =
        Enum.map_reduce(days, level, fn day, rate ->
          # Pulled back towards the level so a year does not wander off.
          drift = (level - rate) / level * 0.02
          rate = rate * (1 + drift + vol * normal.())
          {[Date.to_iso8601(day), "EUR", code, :erlang.float_to_binary(rate, decimals: decimals), "example"], rate}
        end)

      acc ++ walked
  end

header = ~w(rate_date base_currency_id quote_currency_id rate source)

path =
  Path.expand(
    "../packages/alternera_resources_finance/priv/examples/exchange_rates.csv",
    __DIR__
  )

File.write!(path, Enum.map_join([header | rows], "", &(Enum.join(&1, ",") <> "\n")))
IO.puts("Wrote #{length(rows)} rates, #{first} to #{last}, to #{path}")
