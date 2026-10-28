defmodule AlterneraProxyWeb.UserDocs.Search do
  @moduledoc """
  Full-text search over the user guide's compile-time index
  (`AlterneraProxyWeb.UserDocs.search_index/0`): one entry per page and per
  heading. No dependency and no state — the index is ~30 pages of plain
  text, so scoring every entry per keystroke is cheap. Contract:
  `specs/039-user-guide-full/contracts/search.md`.

  Scoring per query token: 12 when it matches a word of the page title, 6
  for a word of the heading, 1 per occurrence in the text (at most 5) — the
  weights are chosen so a title hit always outranks a heading hit, and a
  heading hit always outranks body hits alone. A query token matches a
  word it is a prefix of, so "mock" finds "mocks". Entries scoring 0 are
  dropped; ties keep index order (page order, then heading order).
  """

  alias AlterneraProxyWeb.UserDocs

  @default_limit 12
  @snippet_chars 120
  @max_text_hits 5

  @type result :: %{
          slug: String.t(),
          anchor: String.t() | nil,
          title: String.t(),
          heading: String.t() | nil,
          snippet: String.t(),
          score: pos_integer(),
          pro?: boolean()
        }

  @doc """
  Searches the guide. Options: `limit` (default #{@default_limit}), `index`
  (default the compiled index; tests pass their own).
  """
  @spec search(String.t(), keyword()) :: [result()]
  def search(query, opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    index = Keyword.get_lazy(opts, :index, &UserDocs.search_index/0)

    case tokenize(query) do
      [] ->
        []

      tokens ->
        # Compiled once per query, not once per result.
        matchers = Enum.map(tokens, &token_regex/1)

        index
        |> Enum.with_index()
        |> Enum.map(fn {entry, position} -> {score(entry, tokens), position, entry} end)
        |> Enum.reject(fn {score, _position, _entry} -> score == 0 end)
        |> Enum.sort_by(fn {score, position, _entry} -> {-score, position} end)
        |> Enum.take(limit)
        |> Enum.map(fn {score, _position, entry} -> result(entry, matchers, score) end)
    end
  end

  @doc "Lowercased query words of at least two characters."
  @spec tokenize(String.t()) :: [String.t()]
  def tokenize(query) do
    query
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
    |> Enum.filter(&(String.length(&1) >= 2))
    |> Enum.uniq()
  end

  @title_weight 12
  @heading_weight 6

  defp score(entry, tokens) do
    title_words = words(entry.title)
    heading_words = words(entry.heading || "")
    text_words = words(entry.text)

    Enum.reduce(tokens, 0, fn token, acc ->
      acc +
        if(prefix_of_any?(token, title_words), do: @title_weight, else: 0) +
        if(prefix_of_any?(token, heading_words), do: @heading_weight, else: 0) +
        min(Enum.count(text_words, &String.starts_with?(&1, token)), @max_text_hits)
    end)
  end

  # Unlike tokenize/1, keeps repeats: body occurrences are counted.
  defp words(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
  end

  defp prefix_of_any?(token, words), do: Enum.any?(words, &String.starts_with?(&1, token))

  defp result(entry, matchers, score) do
    %{
      slug: entry.slug,
      anchor: entry.anchor,
      title: entry.title,
      heading: entry.heading,
      snippet: snippet(entry.text, matchers),
      score: score,
      pro?: entry.pro?
    }
  end

  # 120 characters around the first body hit; the section's opening when
  # the hit was in the title or heading only.
  defp snippet(text, matchers) do
    position =
      matchers
      |> Enum.map(&match_position(text, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.min(fn -> nil end)

    case position do
      nil -> clip(text, 0)
      char_pos -> clip(text, max(char_pos - div(@snippet_chars, 3), 0))
    end
  end

  # Caseless and Unicode-aware, and matched against the ORIGINAL text so the
  # offset belongs to the string that gets sliced. Finding the hit in a
  # downcased copy and slicing the original only lines up while downcasing
  # preserves every character's byte length, which Unicode does not promise:
  # `İ` is two bytes and downcases to three, so a hit after one sliced
  # mid-codepoint and raised `ArgumentError` out of the search event.
  defp token_regex(token), do: Regex.compile!(Regex.escape(token), "iu")

  defp match_position(text, regex) do
    case Regex.run(regex, text, return: :index) do
      [{byte_pos, _len} | _] -> text |> binary_part(0, byte_pos) |> String.length()
      _ -> nil
    end
  end

  defp clip(text, start) do
    length = String.length(text)
    start = if start > 0, do: word_boundary(text, start), else: 0
    piece = String.slice(text, start, @snippet_chars)
    prefix = if start > 0, do: "…", else: ""
    suffix = if start + @snippet_chars < length, do: "…", else: ""
    prefix <> String.trim(piece) <> suffix
  end

  # Move the start forward to the next space so the snippet opens on a word.
  defp word_boundary(text, start) do
    rest = String.slice(text, start, 40)

    case :binary.match(rest, " ") do
      {offset, _} -> start + String.length(binary_part(rest, 0, offset)) + 1
      :nomatch -> start
    end
  end
end
