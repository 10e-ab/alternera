---
title: Finance resources
section: Resource packages
order: 10
summary: Currencies, exchange rates, units of measure and VAT codes, the reference data of the finance package, its conversions, and how pipelines use and update them.
verified: "0.1.0"
---

The finance package holds the reference data that order, invoice and
price integrations keep needing: which currencies there are and how many
decimals their amounts carry, how units of measure convert into each
other, and which VAT rate applies to a code. Each tenant keeps its own
records; open them from [**Resources**](app:/resources).

## Currencies

A currency is identified by its ISO 4217 code, three upper-case letters
such as `SEK` or `EUR`, and names the number of decimals its amounts use:
2 for most, 0 for the yen (`JPY`), 3 for the Kuwaiti dinar (`KWD`). A
pipeline that formats or rounds an amount looks the currency up by its
code and reads `decimals`.

## Exchange rates

An exchange rate says how many units of the quote currency one unit of
the base currency buys on a day: base `EUR`, quote `SEK`, rate `11.43`.
There is a record per pair and day, so the history stays: a new day's
rates are new records, and a day's rate can be corrected by editing its
record. Both currencies must exist first.

The exchange rates answer three calculations:

- **convert**: an amount in one currency, in another;
- **rate**: the rate from one currency to another on a day, for a price
  on an earlier date;
- **history**: a pair's rate on every day of a period that has one, the
  last 90 days unless you name `since` and `until` (at most 3660 days).

Each uses the rate on the day it is asked about, today when none is
given: the newest rate on or before that day, found one of three ways,
the newest day winning:

- a rate from the one currency to the other;
- a rate the other way round, inverted;
- a cross rate through a base both are quoted against on the same day:
  with EUR→SEK and EUR→USD kept, SEK→USD is the USD rate divided by the
  SEK rate. A feed of one base's rates therefore converts every pair.
  A cross rate is looked for among the newest 200 rates of the two
  currencies, about 100 days of a daily feed: when one of them has many
  newer rates the other lacks (its feed stopped, say), an older day with
  both is not found, and the answer is that there is no rate.

A conversion's result is rounded half up to the target currency's
`decimals`. **history** carries nothing forward: a day without a rate of
any of the three kinds is left out. A currency against itself is 1, and its
**history** lists each day it has a rate, as base or as quote.

**Convert** above the exchange rates' table converts an amount and says,
in its dialog, the rate it used and the day it is from; change the
amount or the currencies and convert again.

**History**, beside Table and Tree, shows a card per currency pair the
search finds, with a line of its rate over the last 30 days, 90 days,
year or everything kept, the newest rate and its day, the change over the
period and the period's low and high.

### Example rates

The package ships a year of made-up weekday rates of EUR against USD,
SEK, GBP, NOK and JPY in `priv/examples/exchange_rates.csv`. Create those
currencies, then **Import** the file on the exchange rates' page; the
rows name the currencies by their codes.

### Updating the rates every day

A pipeline with a cron trigger keeps the rates current. It needs a proxy
user that pipelines may act as, for the call out. Make a private pipeline
with two Implementation steps:

1. A Request step `fetch`: `GET` the daily reference rates feed of a
   central bank, for the euro
   `https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml`, as
   that proxy user.
2. A Script step in Lua that reads the day and the rates out of the feed
   and stores them with `record_rates`:

```lua
local feed = steps.fetch.body
local day = string.match(feed, "time=['\"](%d%d%d%d%-%d%d%-%d%d)['\"]")
if not day then error("the feed holds no day") end

local rates = {}
for code, rate in string.gmatch(feed, "currency=['\"](%u%u%u)['\"]%s+rate=['\"]([%d%.]+)['\"]") do
  rates[code] = rate
end

local stored = resources.run("finance.exchange_rate", "record_rates",
  {base = "EUR", date = day, rates = rates, source = "central bank daily feed"})
return json.encode(stored), "application/json"
```

Then add a schedule on the [**Triggers**](app:/pipelines?pipelines_tab=triggers)
tab: mode **Cron**, `30 16 * * 1-5` in the feed's time zone (the euro
feed is published around 16:00 Central European Time on working days),
run as the same proxy user, and switch it on. A run stores the day's
rates for every quote currency the tenant keeps and names the others in
`skipped`; run it again on the same day and it updates that day's
records instead of adding more. A feed that sends a rate the resource
refuses stores nothing of that day, and the run fails.

## Units of measure

A unit is either a base unit, with no base unit and no factor, or a
multiple of one: its factor says how many base units one of it makes. With
`G` (gram) as the base unit, `KG` has factor 1000 and base unit `G`. To
convert a quantity into the base unit, multiply it by the unit's factor.
Add the base unit first: a unit can only name a base unit that exists,
and a CSV import may hold both, the base unit's row before the units
built on it. A base unit that other units name cannot be deleted until
they are changed or deleted.

Open a unit's row to see **Conversions**: what one of the unit makes in
each other unit of the same base unit. **Convert** above the table converts
an amount between two units by their codes, the result in its dialog.

**By base unit**, beside Table and Tree, shows a column per base unit with
its multiples and what one of each makes. Its **Convert** buttons open the
**Unit converter** in the Workbench on that unit.

## VAT codes

A VAT code is your own short code, such as `SE25` or `SE12`, for one rate
in one country: the rate in percent and the country's ISO 3166-1 code
(`SE`). `valid_from` records the first day the rate applies. A lookup
finds a code by its code alone, so when a rate changes, either edit the
code (its history keeps the old rate) or create a code of its own for the
new rate, such as `SE25-2027`.

A code that no longer applies can be **Deactivate**d from its row's menu
instead of deleted: it stays, with its history, and the **Active** column
says Inactive. **Activate** in the same menu, or above the table for every
code the search matches, offers it again.

Beside Table and Tree, **By country** shows a card per country with its
codes, highest rate first, and **Rates** shows each code's rate as a bar
against the highest. Both show the codes the search matches.

## Finance overview

**Finance overview**, under the package on
[**Resources**](app:/resources), counts the records of each resource and
lists the VAT codes of one country at a time.

## Unit converter

**Unit converter**, under the package on
[**Resources**](app:/resources) or from a unit's **Convert** in the By
base unit view, opens in the Workbench, where it stays open beside the
page you are on. Type an amount and pick a unit: it shows the amount in
every other unit of the same base unit as you type, to twelve significant
digits (never fewer than the whole number has), and comes back as
you left it after a reload. **Reload** reads the units again after you
change them. It needs the Workbench on.

## Conversions over the API and MCP

The exchange rates' calculations and the units' conversion are actions
of their resource, the same ones the **Convert** buttons run, and read
only: any role in the tenant may run them.

- Over the REST API, under `…/resources/finance/exchange_rate`:
  - `GET …/convert?amount=100&from=SEK&to=EUR` (and `date=2026-11-20` for
    an earlier day's rate) answers the `result`, the `rate` used, its
    `rate_date` and, for a cross rate, the base it went `via`;
  - `GET …/rate?from=EUR&to=SEK&date=2026-06-01` answers the `rate`, its
    `rate_date` and `via`;
  - `GET …/history?from=EUR&to=SEK&since=2026-01-01&until=2026-06-30`
    answers `rates`, a list of `rate_date`, `rate` and `via`, oldest
    first.

  `GET …/resources/finance/unit_of_measure/convert?amount=2&from=KG&to=G`
  answers the `result` in the target unit. See [Resources](resources.md)
  for the API's address and keys.
- Over MCP: `list_resources` names each resource's `calculations`, and
  `run_resource_calculation` runs one, with `resource`
  `finance.exchange_rate` and `calculation` `convert`, `rate` or
  `history`, or `finance.unit_of_measure` and `convert`, and the same
  `input`.

`POST …/resources/finance/exchange_rate/record_rates` with
`{"data": {"base": "EUR", "date": "2026-11-26", "rates": {"SEK": "11.43"}}}`
stores a day's rates as the daily pipeline does; it needs the
`tenant_admin` role. Codes are read in capitals, so a `rates` that names
one currency twice (`usd` and `USD`) is refused.

## In pipelines

A [Resource lookup](plugin-resource_lookup.md) step reads a record by its
code:

```yaml
- plugin: resource_lookup
  configuration:
    resource: finance.vat_code
    key: ${req.json.vat_code}
    target:
      in: vars
      name: vat
```

and a later step reads `${var.vat.rate}`. Currencies and VAT codes keep
their lookups in memory, so pipelines can read them on every request; an
edit reaches every node at once.

A Script step converts with `resources.run`, which runs a resource's
action and answers what it returns:

```lua
local c = resources.run("finance.exchange_rate", "convert",
  {amount = req.json.amount, from = req.json.currency, to = "EUR"})
-- c.result, c.rate, c.rate_date, c.via
```
