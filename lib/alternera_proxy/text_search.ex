defmodule AlterneraProxy.TextSearch do
  @moduledoc """
  The word scoring that the user guide's search
  (`AlterneraProxyWeb.UserDocs.Search`) and the pipeline recipes'
  (`AlterneraProxy.Pipelines.RecipeIndex`) share, so a query ranks the same way
  in both.

  An entry is scored field by field: each query token adds a field's
  weight when it is a prefix of one of that field's words, and, for a
  field weighted `:count`, one per word it is a prefix of, at most five.
  A query token matches a word it is a prefix of, so "mock" finds
  "mocks". No state and no dependency: the indexes are small enough to
  score every entry per query.
  """

  @max_text_hits 5

  @typedoc """
  Each field's text and its weight: a number added once when a token
  matches a word of it, or `:count` for one per matching word (at most
  five).
  """
  @type fields :: [{String.t() | nil, pos_integer() | :count}]

  @doc "Lowercased query words of at least two characters, each once."
  @spec tokenize(String.t()) :: [String.t()]
  def tokenize(query) do
    query
    |> words()
    |> Enum.filter(&(String.length(&1) >= 2))
    |> Enum.uniq()
  end

  @doc "Lowercased words of `text`, repeats kept so occurrences can be counted."
  @spec words(String.t() | nil) :: [String.t()]
  def words(nil), do: []

  def words(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
  end

  @doc """
  The score of `fields` for `tokens` (`tokenize/1`): 0 when no token
  matches.
  """
  @spec score(fields(), [String.t()]) :: non_neg_integer()
  def score(fields, tokens) do
    fields = Enum.map(fields, fn {text, weight} -> {words(text), weight} end)

    Enum.reduce(tokens, 0, fn token, acc ->
      Enum.reduce(fields, acc, fn {words, weight}, acc -> acc + hits(token, words, weight) end)
    end)
  end

  defp hits(token, words, :count),
    do: min(Enum.count(words, &String.starts_with?(&1, token)), @max_text_hits)

  defp hits(token, words, weight) do
    if Enum.any?(words, &String.starts_with?(&1, token)), do: weight, else: 0
  end
end
