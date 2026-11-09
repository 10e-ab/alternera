defmodule AlterneraProxy.Plugin.MigrationGuides do
  @moduledoc """
  Reads a migration guides file: the Markdown a plugin declares with
  `use AlterneraProxy.Plugin, migration_guides: "…"`, and the proxy's own
  shipped guides, in one format.

  A migration guide is what a model reads when a user brings an
  integration from another platform: how that platform's pieces map onto
  the proxy's, the recipes to copy for each mapping, and what has no
  equivalent. One guide is a `#####` section: its heading is the title,
  then a first paragraph, as a recipe's, that holds a description in a
  sentence or two (required) and the lines

    * `platform: <text>` — the platform the guide is a migration from
      (required); a plugin's guide may name a product, since the product
      is its subject;
    * `words: <word>, <word>, …` — that platform's own vocabulary (its
      names for a route, an upstream, a policy), which a search scores
      beside the title and the platform (optional).

  The `platform:` and `words:` lines are left out of the text a model
  reads (`strip/1`); the rest of the section is the guide, its own parts
  under `######` headings. The slug comes from the title as a recipe's
  does (`AlterneraProxy.Plugin.Recipes.slug/1`).

  `problems/1` is what the SDK's test kit (`Plugin.Test.Contract`) and
  `use AlterneraProxy.Plugin` check a declared file with, so a plugin
  cannot ship a guide the proxy could not index.
  """

  alias AlterneraProxy.Plugin.Recipes

  @typedoc "One migration guide of a file."
  @type entry :: %{
          slug: String.t(),
          title: String.t(),
          platform: String.t() | nil,
          words: [String.t()],
          description: String.t(),
          text: String.t()
        }

  @doc "A file's text with each guide's `platform:` and `words:` lines left out."
  @spec strip(String.t()) :: String.t()
  def strip(text) do
    # Only outside the code fences: a configuration a guide quotes may
    # have a `words:` key of its own at the start of a line.
    text
    |> String.split(~r/^```/m)
    |> Enum.with_index()
    |> Enum.map_join("```", fn
      {prose, index} when rem(index, 2) == 0 ->
        String.replace(prose, ~r/^(?:platform|words): .*\n/m, "")

      {fenced, _index} ->
        fenced
    end)
  end

  @doc "The guides of a file's `text`, in file order."
  @spec parse(String.t()) :: [entry()]
  def parse(text) when is_binary(text), do: text |> sections() |> Enum.map(&elem(&1, 0))

  # Each guide with what follows its description paragraph.
  defp sections(text) do
    text
    |> String.split(~r/^(?=##### )/m)
    |> Enum.filter(&String.starts_with?(&1, "##### "))
    |> Enum.map(&entry/1)
  end

  @doc """
  What is wrong with a migration guides file, one line each; `[]` for a
  file the proxy indexes whole: at least one guide, each with a title no
  other has, a `platform:` line, a description and a body after it.
  """
  @spec problems(String.t()) :: [String.t()]
  def problems(text) when is_binary(text) do
    sections = sections(text)
    entries = Enum.map(sections, &elem(&1, 0))

    duplicated =
      entries
      |> Enum.map(& &1.slug)
      |> Enum.frequencies()
      |> Enum.filter(fn {_slug, count} -> count > 1 end)
      |> Enum.map(fn {slug, _count} -> "two guides share the slug #{slug}" end)

    per_entry =
      Enum.flat_map(sections, fn {entry, body} ->
        [
          if(entry.slug == "", do: "#{inspect(entry.title)}: the title has no letter or digit"),
          if(entry.platform in [nil, ""], do: "#{entry.slug}: no platform: line"),
          if(entry.description == "", do: "#{entry.slug}: no description"),
          if(body == "", do: "#{entry.slug}: nothing after the description")
        ]
        |> Enum.reject(&is_nil/1)
      end)

    if(entries == [], do: ["the file holds no ##### migration guide"], else: []) ++
      duplicated ++ per_entry
  end

  def problems(_text), do: ["the migration guides are not text"]

  @doc "A slug from a title, as a recipe's: lowercase, every run of other characters an underscore."
  @spec slug(String.t()) :: String.t()
  defdelegate slug(title), to: Recipes

  defp entry(section) do
    [heading | rest] = String.split(section, "\n", parts: 2)
    title = heading |> String.trim_leading("##### ") |> String.trim()

    [paragraph | after_paragraph] =
      String.split(String.trim_leading(Enum.at(rest, 0) || ""), ~r/\n\s*\n/, parts: 2)

    {keys, prose} =
      paragraph
      |> String.split("\n")
      |> Enum.split_with(&Regex.match?(~r/^(?:platform|words): /, &1))

    {%{
       slug: slug(title),
       title: title,
       platform: key(keys, "platform"),
       words: keys |> key("words") |> words(),
       description: prose |> Enum.join(" ") |> String.trim(),
       text: section |> strip() |> String.trim_trailing()
     }, after_paragraph |> Enum.join() |> String.trim()}
  end

  defp key(lines, name) do
    Enum.find_value(lines, fn line ->
      case String.split(line, ": ", parts: 2) do
        [^name, value] -> String.trim(value)
        _other -> nil
      end
    end)
  end

  defp words(nil), do: []

  defp words(text),
    do:
      text
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
end
