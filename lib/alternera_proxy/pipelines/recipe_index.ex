defmodule AlterneraProxy.Pipelines.RecipeIndex do
  @moduledoc """
  The pipeline recipes as an index a model searches, from three sources:

    * **shipped**: one entry per `#####` section of the guide's recipe
      files (`lib/alternera_proxy/mcp/docs/pipeline_recipes.md` and
      `pipeline_large_bodies.md`), built at compile time;
    * **plugin**: the recipes an installed plugin declares with `use
      AlterneraProxy.Plugin, recipes: "…"` (`RecipeIndex.Source.plugin/1`),
      slugged `<plugin id>/<slug>`, read from the plugin's module;
    * **tenant**: a tenant's own recipes (`Pipelines.Recipe`, the ones that
      are not stale, through the per-node cache of
      `Pipelines.Recipes.for_tenant/1`), slugged `tenant/<slug>`, wherever
      a function takes `tenant_id`.

  A section is a heading, a description paragraph, then its YAML blocks
  (a pipeline and its tests). The description paragraph may hold
  `category: <word>` and `labels: key=value, key=value` lines; they feed
  the search and are stripped from the text served (`text/1`). The slug
  comes from the heading as the guide's topics' do: lowercase, every run
  of other characters an underscore (`AlterneraProxy.Plugin.Recipes`).

  Searching (`search/2`) scores with `AlterneraProxy.TextSearch`: title
  12, description 6, category and label words 6, the section's text 1
  per word. `get_pipeline_guide` serves the results (its `query`
  argument, topic `recipe:<slug>`), and the assistant names the best
  ones on the user's message (`hint/1`) and on `get_pipeline_text`'s
  note (`match/1`). It lives beside the pipelines rather than with the
  MCP tools because the assistant's conversation reads it too, and the
  MCP tools depend on the assistant.

  **The tenant's wins.** A tenant recipe is the house way: in a search or
  a hint it comes first on a tie, and one saved under a shipped or plugin
  recipe's slug replaces it (`shadowed/1`): `fetch/2` of the bare slug
  serves the tenant's, and the shipped one leaves the search and the
  hints while the tenant's stands.
  """

  alias AlterneraProxy.Pipelines.Hooks
  alias AlterneraProxy.Pipelines.PluginRegistry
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

  @doc "The recipes of the guide's own files, in file order."
  @spec shipped() :: [entry()]
  def shipped, do: @entries

  @doc """
  The recipes the installed plugins declare (`PluginRegistry.all/0`,
  `Source.plugin/1`), in the registry's order. Read from the modules on
  each call: a few small files, parsed in well under a millisecond.
  """
  @spec plugin_entries() :: [entry()]
  def plugin_entries, do: Enum.flat_map(PluginRegistry.all(), &Source.plugin/1)

  @doc "Every shipped recipe: the guide's files, then the plugins', in that order."
  @spec entries() :: [entry()]
  def entries, do: @entries ++ plugin_entries()

  @doc "Every shipped and plugin recipe, then the tenant's own that are not stale, by title."
  @spec entries(String.t() | nil) :: [entry()]
  def entries(tenant_id), do: entries() ++ tenant_entries(tenant_id)

  @doc "The tenant's own recipes that are not stale, by title, as entries."
  @spec tenant_entries(String.t() | nil) :: [entry()]
  def tenant_entries(nil), do: []
  def tenant_entries(tenant_id), do: tenant_id |> Recipes.for_tenant() |> Enum.map(&entry/1)

  @doc """
  The slugs of the shipped and plugin recipes the tenant's own replace: a
  tenant recipe of the same bare slug (`tenant/<slug>` against `<slug>`;
  a plugin's `<id>/<slug>` has no bare twin and is never replaced). A
  tenant recipe the tenant turned off replaces nothing.
  """
  @spec shadowed(String.t() | nil) :: MapSet.t(String.t())
  def shadowed(tenant_id) do
    tenant_id
    |> enabled_tenant_entries()
    |> Enum.map(fn entry -> String.replace_prefix(entry.slug, "tenant/", "") end)
    |> MapSet.new()
    |> MapSet.intersection(MapSet.new(@entries, & &1.slug))
  end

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
      source: :tenant,
      plugin: nil,
      text:
        "##### #{recipe.title}\n\n#{recipe.description}\n\n" <>
          "```yaml\n#{String.trim_trailing(recipe.pipeline_text)}\n```\n\n" <>
          "```yaml\n#{String.trim_trailing(recipe.tests_text)}\n```"
    }
  end

  @doc """
  The recipe `slug`, or nil: the tenant's own first (`tenant/<slug>`, or
  a bare slug the tenant has a recipe of, which a model asks for without
  its `tenant/` and which replaces a shipped one of the same slug), then
  the shipped and the plugins' (`<plugin id>/<slug>`).
  """
  @spec fetch(String.t(), String.t() | nil) :: entry() | nil
  def fetch(slug, tenant_id \\ nil)

  def fetch("tenant/" <> _rest = slug, tenant_id),
    do: Enum.find(enabled_tenant_entries(tenant_id), &(&1.slug == slug))

  def fetch(slug, tenant_id) do
    (tenant_id && fetch("tenant/" <> slug, tenant_id)) || shipped_entry(slug, tenant_id)
  end

  # A shipped or plugin recipe, unless the tenant turned it off.
  defp shipped_entry(slug, tenant_id) do
    if MapSet.member?(disabled(tenant_id), slug),
      do: nil,
      else: Enum.find(entries(), &(&1.slug == slug))
  end

  @doc """
  The slugs of the recipes the tenant turned off on its Assistant context
  page (`Pipelines.Hooks.disabled_recipes/1`): `fetch/2`, `candidates/1`
  and `shadowed/1` leave them out, and so does the recipes topic. Empty
  without a tenant.
  """
  @spec disabled(String.t() | nil) :: MapSet.t(String.t())
  def disabled(nil), do: MapSet.new()
  def disabled(tenant_id), do: Hooks.disabled_recipes(tenant_id)

  defp enabled_tenant_entries(tenant_id) do
    off = disabled(tenant_id)
    Enum.reject(tenant_entries(tenant_id), &MapSet.member?(off, &1.slug))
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
  3), each scoring at least `min_score` (default 1). Ties keep the
  candidates' order: the tenant's own, then the shipped, then the plugins'.
  `text?: false` leaves the section's text out of the score. With
  `tenant_id`, the tenant's own recipes are searched too, first on a tie,
  and a shipped recipe the tenant's replace is left out.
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

  @doc """
  The entries a search or a hint ranks, in tie order: the tenant's own
  first, then the shipped and the plugins' without those the tenant's
  replace (`shadowed/1`), and none the tenant turned off (`disabled/1`).
  """
  @spec candidates(String.t() | nil) :: [entry()]
  def candidates(nil), do: entries()

  def candidates(tenant_id) do
    left_out = MapSet.union(shadowed(tenant_id), disabled(tenant_id))

    enabled_tenant_entries(tenant_id) ++
      Enum.reject(entries(), &MapSet.member?(left_out, &1.slug))
  end

  @doc """
  The words of `query` a search scores: lowercase, two characters at
  least, without the words every message is made of, each plural as its
  singular ("answers" is no prefix of "Answer"). `Assistant.MigrationGuides`
  searches with the same.
  """
  @spec tokens(String.t()) :: [String.t()]
  def tokens(query) do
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
