defmodule AlterneraProxy.Plugin.Editor.RowErrors do
  @moduledoc """
  A step's save errors split by the row of a list they are about, for an
  editor that shows each at its row (`Plugin.RowError` reads the row:
  `To row 2 (…): …`, `input 3: …`, `Set value 1: …`, after at most one
  `<Plugin name>: `). `TargetList` splits its To rows with it, the Set
  editor its values and the Call editor its inputs.
  """

  alias AlterneraProxy.Plugin.RowError

  @doc """
  `errors` split by the `label` row they are about: a map of row (from 0,
  below `count`) to the first reason about it, without its `<label> N
  (…):`, passed through `reword` (an editor that draws its rows by names
  of its own says them so) and then capitalised (a later reason about the
  same row is left out), and the other messages, unchanged and in order.
  A message about a row past the last stays among the others, so the
  editor can show it above the list rather than lose it.
  """
  @spec split([term()] | nil, String.t(), non_neg_integer(), (String.t() -> String.t())) ::
          {%{non_neg_integer() => String.t()}, [term()]}
  def split(errors, label, count, reword \\ & &1) do
    {by_row, rest} =
      Enum.reduce(errors || [], {%{}, []}, fn message, {by_row, rest} ->
        case RowError.parse(message, label) do
          {at, reason} when at < count ->
            {Map.put_new_lazy(by_row, at, fn -> capitalize(reword.(reason)) end), rest}

          _other ->
            {by_row, [message | rest]}
        end
      end)

    {by_row, Enum.reverse(rest)}
  end

  @doc "`text` with its first letter in upper case."
  @spec capitalize(String.t()) :: String.t()
  def capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  def capitalize(text), do: text
end
