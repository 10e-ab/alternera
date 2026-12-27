defmodule Alternera.DraftTokenText do
  @moduledoc """
  What a draft token looks like (`Proxy.DraftCall`), for the code below the
  proxy that must keep one out of what is stored: `DataRedactor` masks
  every token in a recorded header or URL, whatever the tenant redacts.
  """

  @prefix "alternera_dt_"
  @masked @prefix <> "[REDACTED]"

  @doc "What every draft token starts with."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc """
  `value` with every draft token in it replaced: a text, or each text of a list
  or a tuple. A value that is to be inspected is masked first: `inspect/1`
  writes a text with a byte it cannot print as numbers, which hide the token
  from this and not from a reader.
  """
  @spec mask(term()) :: term()
  def mask(text) when is_binary(text) do
    if :binary.match(text, @prefix) == :nomatch,
      do: text,
      else: Regex.replace(~r/alternera_dt_[A-Za-z0-9_-]+/, text, @masked)
  end

  def mask(values) when is_list(values), do: Enum.map(values, &mask/1)

  def mask(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> mask() |> List.to_tuple()

  def mask(value), do: value
end
