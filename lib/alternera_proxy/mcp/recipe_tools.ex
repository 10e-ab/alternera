defmodule AlterneraProxy.Mcp.RecipeTools do
  @moduledoc """
  The MCP tools for a tenant's own recipes (`Pipelines.Recipe`):
  `list_recipes`, `save_recipe` and `delete_recipe`, whose actions are in
  `Mcp.PipelinesTools`.

  A save goes through `Mcp.RecipeCheck`, so a recipe is kept only when its
  tests pass on it; with `pipeline_id` the recipe is the stored pipeline's
  text and its stored tests, as `get_pipeline_text` gives them. The
  assistant has `save_recipe` alone, and its call waits for the user's
  card (`Assistant.ToolScope.needs_card/0`): it reads recipes through
  `get_pipeline_guide`, and deleting one is left to a person.
  """

  require Logger

  alias AlterneraProxy.Mcp.PipelineTextTools
  alias AlterneraProxy.Mcp.RecipeCheck
  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxy.Pipelines.Recipes

  @fields [:title, :description, :category, :labels, :pipeline_text, :tests_text]

  @doc """
  The tenant's recipes, stale ones included and marked, then the shipped
  ones: slug (as `get_pipeline_guide` takes it after `recipe:`), title,
  description and category.
  """
  @spec list(map()) :: {:ok, map()} | {:error, String.t()}
  def list(context) do
    case Recipes.list(context.tenant) do
      {:ok, recipes} -> {:ok, %{tenant: Enum.map(recipes, &listed/1), shipped: shipped()}}
      # Logged by Recipes.list/1.
      {:error, _error} -> {:error, "could not read this tenant's recipes; try again"}
    end
  end

  defp listed(recipe) do
    %{
      id: recipe.id,
      slug: "tenant/" <> recipe.slug,
      title: recipe.title,
      description: recipe.description,
      category: recipe.category,
      stale: recipe.stale,
      stale_reason: recipe.stale_reason
    }
  end

  defp shipped do
    for entry <- RecipeIndex.entries(),
        do: Map.take(entry, [:slug, :title, :description, :category])
  end

  @doc """
  Saves a recipe from `arguments`: a new one, or over `recipe_id`. With
  `pipeline_id` and no `pipeline_text`, the texts are the stored
  pipeline's and its tests'.
  """
  @spec save(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save(arguments, context) do
    with {:ok, attrs} <- attrs(arguments, context),
         {:ok, recipe} <- write(arguments[:recipe_id], attrs, context) do
      {:ok,
       %{
         saved: true,
         recipe_id: recipe.id,
         slug: "tenant/" <> recipe.slug,
         note:
           "Saved. A model finds it with get_pipeline_guide and a query, and reads it as " <>
             "topic recipe:tenant/#{recipe.slug}."
       }}
    end
  end

  @doc "Deletes the recipe `recipe_id`."
  @spec delete(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def delete(%{recipe_id: id}, context) do
    with {:ok, recipe} <- fetch(id, context),
         :ok <- Recipe.delete_recipe(recipe, actor: context.actor, tenant: context.tenant) do
      {:ok, %{deleted: true, slug: "tenant/" <> recipe.slug}}
    else
      {:error, error} -> refused("delete recipe #{id}", error)
    end
  end

  defp attrs(arguments, context) do
    attrs =
      arguments
      |> Map.take(@fields)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    case arguments[:pipeline_id] do
      nil -> {:ok, attrs}
      id -> from_pipeline(id, attrs, context)
    end
  end

  # The stored pipeline's text and tests, unless the call gave its own.
  defp from_pipeline(id, attrs, context) do
    case PipelineTextTools.get(%{pipeline_id: id}, context) do
      {:ok, %{text: text} = got} when is_binary(got.tests) ->
        {:ok,
         attrs
         |> Map.put_new(:pipeline_text, text)
         |> Map.put_new(:tests_text, got.tests)
         |> Map.put(:source_pipeline_id, id)}

      {:ok, _no_tests} ->
        {:error,
         "pipeline #{id} has no tests; a recipe is kept only with tests that pass on it, so " <>
           "give tests_text, or add the tests to the pipeline first"}

      {:error, message} ->
        Logger.warning("save_recipe could not read pipeline #{id}: #{inspect(message)}")
        {:error, "could not read pipeline #{id}: #{message}"}
    end
  end

  defp write(nil, attrs, context) do
    attrs
    |> RecipeCheck.create(context.tenant, context.actor)
    |> result("create a recipe")
  end

  defp write(id, attrs, context) do
    with {:ok, recipe} <- fetch(id, context) do
      recipe
      |> RecipeCheck.update(attrs, context.actor)
      |> result("update recipe #{id}")
    end
  end

  defp fetch(id, context) do
    case Recipe.get_recipe(id, actor: context.actor, tenant: context.tenant) do
      {:ok, recipe} ->
        {:ok, recipe}

      {:error, error} ->
        Logger.warning("Recipe #{id} not found for an MCP call: #{inspect(error)}")
        {:error, "there is no recipe #{id} in this tenant; list_recipes gives their ids"}
    end
  end

  defp result({:ok, recipe}, _what), do: {:ok, recipe}
  defp result({:error, error}, what), do: refused(what, error)

  defp refused(what, message) when is_binary(message) do
    Logger.warning("Could not #{what}: #{message}")
    {:error, message}
  end

  defp refused(what, error) do
    Logger.warning("Could not #{what}: #{inspect(error)}")
    {:error, error |> Ash.Error.to_error_class() |> Exception.message()}
  end
end
