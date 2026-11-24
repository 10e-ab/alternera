---
title: Finance resources
section: Resource packages
order: 10
summary: Currencies, units of measure and VAT codes, the reference data of the finance package, and how pipelines use them.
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
an amount between two units by their codes.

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
every other unit of the same base unit as you type, and comes back as
you left it after a reload. **Reload** reads the units again after you
change them. It needs the Workbench on.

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
