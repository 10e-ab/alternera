defmodule AlterneraProxy.Pipelines.RecipeIndex do
  @moduledoc """
  The pipeline recipes as an index a model searches, one entry per
  `#####` section of the guide's recipe files
  (`lib/alternera_proxy/mcp/docs/pipeline_recipes.md` and
  `pipeline_large_bodies.md`), built at compile time.

  A section is a heading, a description paragraph, then its YAML blocks
  (a pipeline and its tests). The description paragraph may hold
  `category: <word>` and `labels: key=value, key=value` lines; they feed
  the search and are stripped from the text served (`text/1`). The slug
  comes from the heading as the guide's topics' do: lowercase, every run
  of other characters an underscore.

  Searching (`search/2`) scores with `AlterneraProxy.TextSearch`: title
  12, description 6, category and label words 6, the section's text 1
  per word. `get_pipeline_guide` serves the results (its `query`
  argument, topic `recipe:<slug>`), and the assistant names the best
  ones on the user's message (`hint/1`) and on `get_pipeline_text`'s
  note (`match/1`). It lives beside the pipelines rather than with the
  MCP tools because the assistant's conversation reads it too, and the
  MCP tools depend on the assistant.

  A tenant's own recipes (`Pipelines.Recipe`, the ones that are not
  stale, through the per-node cache of `Pipelines.Recipes.for_tenant/1`)
  join the shipped ones wherever a function takes `tenant_id`: their
  slugs are `tenant/<slug>`, they come after the shipped ones in a list,
  and a search or a hint ranks them first on a tie, so a tenant's own
  way of doing a thing wins over the shipped one that scores the same.
  """

  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.RecipeIndex.Source
  alias AlterneraProxy.Pipelines.Recipes
  alias AlterneraProxy.TextSearch

  @docs Path.expand("../mcp/docs", __DIR__)
  @files [
    {"recipes", Path.join(@docs, "pipeline_recipes.md")},
    {"large-bodies", Path.join(@docs, "pipeline_large_bodies.md")}
  ]

  for {_topic, path} <- @files, do: @external_resource(path)

  @type entry :: Source.entry()

  # Words a message is made of whatever it asks: they matched titles
  # ("a", "to", "the") and named recipes for "can you help me". Every
  # recipe is about a pipeline, so that word tells none apart.
  @stop_words ~w(a an and any are as at be but by can could do does for from
                 get have help how i if in is it its me my need of on or our
                 pipeline pipelines please should so some that the their them
                 then there this to us want we what when where which will with
                 would you your)

  @title 12
  @description 6
  @tags 6

  @doc "A file's text with each recipe's `category:` and `labels:` lines left out."
  @spec strip(String.t()) :: String.t()
  defdelegate strip(text), to: Source

  @doc "A slug from a title, as the guide's topics take theirs."
  @spec slug(String.t()) :: String.t()
  defdelegate slug(title), to: Source

  @entries Enum.flat_map(@files, fn {topic, path} -> Source.parse(File.read!(path), topic) end)

  @doc "Every shipped recipe, in file order."
  @spec entries() :: [entry()]
  def entries, do: @entries

  @doc "Every shipped recipe, then the tenant's own that are not stale, by title."
  @spec entries(String.t() | nil) :: [entry()]
  def entries(tenant_id), do: @entries ++ tenant_entries(tenant_id)

  @doc "The tenant's own recipes that are not stale, by title, as entries."
  @spec tenant_entries(String.t() | nil) :: [entry()]
  def tenant_entries(nil), do: []
  def tenant_entries(tenant_id), do: tenant_id |> Recipes.for_tenant() |> Enum.map(&entry/1)

  @doc """
  A tenant's recipe as an index entry: slug `tenant/<slug>`, and a text
  laid out as a shipped recipe's section, its pipeline then its tests.
  """
  @spec entry(Recipe.t()) :: entry()
  def entry(%Recipe{} = recipe) do
    %{
      slug: "tenant/" <> recipe.slug,
      title: recipe.title,
      description: recipe.description,
      category: to_string(recipe.category),
      labels: Map.new(recipe.labels || %{}, fn {key, value} -> {to_string(key), value} end),
      topic: "tenant",
      index?: true,
      text:
        "##### #{recipe.title}\n\n#{recipe.description}\n\n" <>
          "```yaml\n#{String.trim_trailing(recipe.pipeline_text)}\n```\n\n" <>
          "```yaml\n#{String.trim_trailing(recipe.tests_text)}\n```"
    }
  end

  @doc """
  The recipe `slug`, shipped or (`tenant/<slug>`) the tenant's own, or
  nil. A bare slug no shipped recipe has is looked up among the tenant's.
  """
  @spec fetch(String.t(), String.t() | nil) :: entry() | nil
  def fetch(slug, tenant_id \\ nil)

  def fetch("tenant/" <> _rest = slug, tenant_id),
    do: Enum.find(tenant_entries(tenant_id), &(&1.slug == slug))

  # A shipped slug first; then the tenant's of that slug, which a model
  # asks for without its `tenant/` (each local eval run did so first).
  def fetch(slug, tenant_id) do
    Enum.find(@entries, &(&1.slug == slug)) ||
      if tenant_id, do: fetch("tenant/" <> slug, tenant_id)
  end

  @doc """
  The recipe `slug` as `get_pipeline_guide` serves it (topic
  `recipe:<slug>`): its section, then how to use it.
  """
  @spec text(entry()) :: String.t()
  def text(entry) do
    entry.text <>
      "\n\nCopy it, change the names, host and values, then pass the pipeline as text " <>
      "and the test as tests to check_pipeline_text, and once they pass, to save_pipeline_text.\n"
  end

  @doc "One line naming a recipe, for an index or a search result."
  @spec line(entry()) :: String.t()
  def line(entry), do: "- recipe:#{entry.slug}: #{entry.title}. #{entry.description}"

  @doc """
  The recipes that fit `query` best, best first, at most `limit` (default
  3), each scoring at least `min_score` (default 1). Ties keep file order.
  `text?: false` leaves the section's text out of the score. With
  `tenant_id`, the tenant's own recipes are searched too, first on a tie.
  """
  @spec search(String.t(), keyword()) :: [entry()]
  def search(query, opts \\ []) do
    limit = Keyword.get(opts, :limit, 3)
    min_score = Keyword.get(opts, :min_score, 1)
    text? = Keyword.get(opts, :text?, true)

    case tokens(query) do
      [] ->
        []

      tokens ->
        opts[:tenant_id]
        |> candidates()
        |> Enum.with_index()
        |> Enum.map(fn {entry, position} -> {score(entry, tokens, text?), position, entry} end)
        |> Enum.filter(fn {score, _position, _entry} -> score >= min_score end)
        |> Enum.sort_by(fn {score, position, _entry} -> {-score, position} end)
        |> Enum.take(limit)
        |> Enum.map(&elem(&1, 2))
    end
  end

  # The tenant's own first, so a tie in the score goes to them.
  defp candidates(tenant_id), do: tenant_entries(tenant_id) ++ @entries

  # A plural finds its singular too: "answers" is no prefix of "Answer".
  defp tokens(query) do
    (TextSearch.tokenize(query) -- @stop_words)
    |> Enum.map(&singular/1)
    |> Enum.uniq()
  end

  defp singular(word) do
    if String.length(word) > 3 and String.ends_with?(word, "s") and
         not String.ends_with?(word, "ss"),
       do: String.slice(word, 0..-2//1),
       else: word
  end

  defp score(entry, tokens, text?) do
    fields = [{entry.title, @title}, {entry.description, @description}, {tags(entry), @tags}]
    TextSearch.score(if(text?, do: fields ++ [{entry.text, :count}], else: fields), tokens)
  end

  defp tags(entry),
    do: Enum.join([entry.category || "" | Enum.flat_map(entry.labels, &Tuple.to_list/1)], " ")

  # A message names a recipe only by words of the recipe's title,
  # description, category or labels, never its YAML: the recipes' hosts
  # and names (api.shop.example, orders) are what users' own pipelines are
  # called too, and named the host recipe for a message that only renamed
  # a host pattern (research §26).
  @hint_min 12

  @doc """
  At most two recipes that fit the user's message `text` well enough to
  name beside it (`PageContext.api_message/3`): a word of it in a title,
  or two in descriptions, categories or labels.
  """
  @spec hint(String.t(), String.t() | nil) :: [entry()]
  def hint(text, tenant_id \\ nil),
    do: search(text, limit: 2, min_score: @hint_min, text?: false, tenant_id: tenant_id)

  @doc """
  At most two recipes whose category and labels fit `words` (a pipeline's
  plugins, sides and parts, as `get_pipeline_text` gathers them), best
  first: those with the most of them, two at least.
  """
  @spec match([String.t()], String.t() | nil) :: [entry()]
  def match(words, tenant_id \\ nil) do
    words = words |> Enum.flat_map(&TextSearch.words/1) |> Enum.uniq()

    tenant_id
    |> candidates()
    |> Enum.with_index()
    |> Enum.map(fn {entry, position} ->
      tags = entry |> tags() |> TextSearch.words()
      {Enum.count(words, &(&1 in tags)), position, entry}
    end)
    |> Enum.filter(fn {count, _position, _entry} -> count >= 2 end)
    |> Enum.sort_by(fn {count, position, _entry} -> {-count, position} end)
    |> Enum.take(2)
    |> Enum.map(&elem(&1, 2))
  end
end
