defmodule Alternera.CSVFormula do
  @moduledoc """
  Keeps a text cell of an exported CSV file from running as a spreadsheet
  formula. A spreadsheet runs a cell that starts with `=`, `+`, `-`, `@`, a
  tab or a carriage return as a formula, so a text someone else wrote (a
  record's field, a host name a client sent) could run in the spreadsheet
  of whoever exports it. `neutralise/1` writes such a text with a leading
  `'`, which the spreadsheet shows as text, and `restore/1` takes it off
  again on import. A text already starting with `'`s before such a
  character gets one more, so the round trip gives back every value
  exactly. Numbers, dates and the like are never passed here.

  Used by `Resources.Records`' CSV export and import and by
  `Landscape.KeyExchangeInventory.export/2`.
  """

  @formula_like ~r/\A'*[=+\-@\t\r]/

  @doc "The text as a cell a spreadsheet shows as text."
  @spec neutralise(String.t()) :: String.t()
  def neutralise(text) when is_binary(text) do
    if Regex.match?(@formula_like, text), do: "'" <> text, else: text
  end

  @doc "The text `neutralise/1` was given, from the cell it wrote."
  @spec restore(String.t()) :: String.t()
  def restore("'" <> rest = text) do
    if Regex.match?(@formula_like, rest), do: rest, else: text
  end

  def restore(text) when is_binary(text), do: text
end
