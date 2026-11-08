defmodule AlterneraProxy.Plugin.Recipes do
  @moduledoc """
  Reads a recipes file: the Markdown a plugin declares with
  `use AlterneraProxy.Plugin, recipes: "…"`, and the proxy's own recipe
  files, in one format.

  A recipe is a `#####` section: its heading is the title, the paragraph
  under it the description, then its YAML blocks, a pipeline and its tests
  (a recipe with a private helper has three: the helper, the caller, the
  tests). The description paragraph may hold `category: <word>` and
  `labels: key=value, key=value` lines, which a search scores and which
  `strip/1` leaves out of the text a model reads. The sections after an
  `<!-- index -->` line are `index?`: the proxy's aggregate recipes topic
  lists them by one line instead of in full. The slug comes from the
  title: lowercase, every run of other characters an underscore.

  `problems/1` is what the SDK's test kit (`Plugin.Test.Contract`) checks a
  declared file with, so a plugin's own suite fails on a recipe the proxy
  could not index.
  """

  @typedoc "One recipe of a file, with `topic`, the guide topic of the file it came from."
  @type entry :: %{
          slug: String.t(),
          title: String.t(),
          description: String.t(),
          category: String.t() | nil,
          labels: %{String.t() => String.t()},
          topic: String.t(),
          index?: boolean(),
          text: String.t()
        }

  @categories ~w(headers body routing answering auth caching testing other)

  @doc "The categories a recipe may name, the proxy's own and a tenant's alike."
  @spec categories() :: [String.t()]
  def categories, do: @categories

  @doc "A file's text with each recipe's `category:` and `labels:` lines left out."
  @spec strip(String.t()) :: String.t()
  def strip(text) do
    # Only outside the code fences: a pipeline's YAML may have a `labels:`
    # key of its own at the start of a line.
    text
    |> String.split(~r/^```/m)
    |> Enum.with_index()
    |> Enum.map_join("```", fn
      {prose, index} when rem(index, 2) == 0 ->
        String.replace(prose, ~r/^(?:category|labels): .*\n/m, "")

      {fenced, _index} ->
        fenced
    end)
  end

  @doc "The recipes of a file's `text`, served under the guide topic `topic`."
  @spec parse(String.t(), String.t()) :: [entry()]
  def parse(text, topic) do
    {before_index, after_index} =
      case String.split(text, "<!-- index -->", parts: 2) do
        [head, tail] -> {head, tail}
        [head] -> {head, ""}
      end

    sections(before_index, topic, false) ++ sections(after_index, topic, true)
  end

  @doc """
  The prose before a file's first recipe: the topic's introduction, as the
  proxy's aggregate recipes topic opens with it.
  """
  @spec intro(String.t()) :: String.t()
  def intro(text) do
    text
    |> String.split(~r/^(?=##### )/m, parts: 2)
    |> hd()
    |> strip()
  end

  @doc """
  What is wrong with a recipes file, as one line each; `[]` for a file the
  proxy indexes whole: at least one recipe, each with a title no other
  has, a description, a category of `categories/0`, well-formed labels and
  two or three YAML blocks.
  """
  @spec problems(String.t()) :: [String.t()]
  def problems(text) when is_binary(text) do
    entries = parse(text, "check")

    duplicated =
      entries
      |> Enum.map(& &1.slug)
      |> Enum.frequencies()
      |> Enum.filter(fn {_slug, count} -> count > 1 end)
      |> Enum.map(fn {slug, _count} -> "two recipes share the slug #{slug}" end)

    per_entry =
      Enum.flat_map(entries, fn entry ->
        blocks = length(Regex.scan(~r/```yaml\n.*?```/s, entry.text))

        [
          if(entry.description == "", do: "#{entry.slug}: no description"),
          if(entry.category not in @categories,
            do:
              "#{entry.slug}: category #{inspect(entry.category)} is none of " <>
                Enum.join(@categories, ", ")
          ),
          if(blocks not in [2, 3],
            do: "#{entry.slug}: #{blocks} yaml block(s); a recipe has a pipeline and its tests"
          )
        ]
        |> Enum.reject(&is_nil/1)
      end)

    if(entries == [], do: ["the file holds no ##### recipe"], else: []) ++
      duplicated ++ per_entry
  rescue
    error in ArgumentError -> [Exception.message(error)]
  end

  def problems(_text), do: ["the recipes are not text"]

  defp sections(text, topic, index?) do
    text
    |> String.split(~r/^(?=##### )/m)
    |> Enum.filter(&String.starts_with?(&1, "##### "))
    |> Enum.map(&entry(&1, topic, index?))
  end

  defp entry(section, topic, index?) do
    [heading | rest] = String.split(section, "\n", parts: 2)
    title = heading |> String.trim_leading("##### ") |> String.trim()
    body = Enum.at(rest, 0) || raise ArgumentError, "recipe #{inspect(title)} has no text"
    [paragraph | _] = String.split(String.trim_leading(body), ~r/\n\s*\n/, parts: 2)

    {keys, prose} =
      paragraph
      |> String.split("\n")
      |> Enum.split_with(&Regex.match?(~r/^(?:category|labels): /, &1))

    %{
      slug: slug(title),
      title: title,
      description: prose |> Enum.join(" ") |> String.trim(),
      category: key(keys, "category"),
      labels: labels(key(keys, "labels"), title),
      topic: topic,
      index?: index?,
      text: section |> strip() |> String.trim_trailing()
    }
  end

  defp key(lines, name) do
    Enum.find_value(lines, fn line ->
      case String.split(line, ": ", parts: 2) do
        [^name, value] -> String.trim(value)
        _other -> nil
      end
    end)
  end

  defp labels(nil, _title), do: %{}

  # A recipe file is read at compile time; a label that is not key=value
  # stops the build with the recipe's title rather than a bare MatchError.
  defp labels(text, title) do
    text
    |> String.split(",", trim: true)
    |> Map.new(fn pair ->
      case pair |> String.trim() |> String.split("=", parts: 2) do
        [key, value] ->
          {key, value}

        _other ->
          raise ArgumentError,
                "recipe #{inspect(title)}: a label is key=value, got #{inspect(String.trim(pair))}"
      end
    end)
  end

  @doc "A slug from a title: lowercase, every run of other characters an underscore."
  @spec slug(String.t()) :: String.t()
  def slug(title) do
    title
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end
end
