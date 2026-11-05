defmodule AlterneraProxy.Plugin.RowError do
  @moduledoc """
  Reads back a save error about one row of a list in a step's settings,
  for an editor that shows it at that row.

  A plugin refuses a row as `<label> N: reason`, rows counted from 1,
  with an optional `(…)` after the number that says what the row is:
  `To row 2 (headers · etag): …` (`Plugin.Targets`), `input 3: …`,
  `Set value 1: …`. In front of it goes at most one `<Plugin name>: `
  (`Store: To row 2 (body): …`, `Call: input 1: …`).
  """

  @doc """
  The row `message` is about, counted from 0, and the reason as written;
  nil when it is not a refusal of a `label` row.

      iex> AlterneraProxy.Plugin.RowError.parse("Call: input 2: page is passed twice", "input")
      {1, "page is passed twice"}

      iex> AlterneraProxy.Plugin.RowError.parse("Call: a call names the pipeline it runs", "input")
      nil
  """
  @spec parse(term(), String.t()) :: {non_neg_integer(), String.t()} | nil
  def parse(message, label) when is_binary(message) and is_binary(label) do
    case Regex.run(pattern(label), message) do
      [_, row, reason] -> {String.to_integer(row) - 1, reason}
      nil -> nil
    end
  end

  def parse(_message, _label), do: nil

  defp pattern(label),
    do: ~r/^(?:[^:\n]+: )?#{Regex.escape(label)} ([1-9]\d*)(?: \([^)]*\))?: (.*)$/s
end
