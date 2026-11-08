defmodule AlterneraProxy.Pipelines.RecipeIndex.Source do
  @moduledoc """
  The proxy's side of the recipe-file format: `AlterneraProxy.Plugin.Recipes`
  (the SDK) reads a file into entries, for the guide's own files and for a
  plugin's `recipes:` alike, and this module marks where each entry came
  from (`source`, `plugin`) for `RecipeIndex`. The sections after an
  `<!-- index -->` line are `index?`: the aggregate recipes topic lists
  them by one line instead of in full.
  """

  alias AlterneraProxy.Plugin.Recipes

  @typedoc """
  One recipe: its slug (`<plugin id>/<slug>` for a plugin's, `tenant/<slug>`
  for a tenant's), where it comes from (`source`; `plugin`, the plugin's
  id, for a plugin's; `topic`, the guide topic of its file) and what it
  holds.
  """
  @type entry :: %{
          slug: String.t(),
          title: String.t(),
          description: String.t(),
          category: String.t() | nil,
          labels: %{String.t() => String.t()},
          topic: String.t(),
          index?: boolean(),
          source: :shipped | :plugin | :tenant,
          plugin: String.t() | nil,
          text: String.t()
        }

  @doc "A file's text with each recipe's `category:` and `labels:` lines left out."
  @spec strip(String.t()) :: String.t()
  defdelegate strip(text), to: Recipes

  @doc "The prose before a file's first recipe."
  @spec intro(String.t()) :: String.t()
  defdelegate intro(text), to: Recipes

  @doc "The shipped recipes of a file's `text`, served under the guide topic `topic`."
  @spec parse(String.t(), String.t()) :: [entry()]
  def parse(text, topic) do
    for entry <- Recipes.parse(text, topic),
        do: Map.merge(entry, %{source: :shipped, plugin: nil})
  end

  @doc """
  The recipes a plugin declares (`recipes/0`, from `use AlterneraProxy.Plugin,
  recipes: "…"`), slugged `<plugin id>/<slug>` under the topic
  `plugin:<id>`, all of them index entries; none for a plugin without.
  """
  @spec plugin(module()) :: [entry()]
  def plugin(plugin) do
    Code.ensure_loaded(plugin)

    case function_exported?(plugin, :recipes, 0) && plugin.recipes() do
      text when is_binary(text) ->
        id = plugin.__plugin__().id

        for entry <- Recipes.parse(text, "plugin:" <> id) do
          Map.merge(entry, %{
            slug: id <> "/" <> entry.slug,
            index?: true,
            source: :plugin,
            plugin: id
          })
        end

      _none ->
        []
    end
  end

  @doc "A slug from a title, as the guide's topics take theirs."
  @spec slug(String.t()) :: String.t()
  defdelegate slug(title), to: Recipes
end
