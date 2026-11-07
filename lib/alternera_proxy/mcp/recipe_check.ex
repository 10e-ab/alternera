defmodule AlterneraProxy.Mcp.RecipeCheck do
  @moduledoc """
  The one way a tenant's recipe (`Pipelines.Recipe`) is saved: its texts
  are checked as `check_pipeline_text` checks a pipeline with its tests
  (`PipelineTextTools.check/2`, under the caller and the tenant's
  settings), and only then is the resource's action run, with the private
  argument `checked` that the action asks for. The check lives in this
  layer and the Pipelines domain may not call it, so every caller goes
  through here:

    * `create/3` and `update/3`: the editor's form and the MCP tool. A
      text that does not read, a test that fails or a test holding a
      masked value refuses the save, with the failing tests in the
      message.
    * `import_create/3` and `import_replace/3`: an import. A failing
      check does not refuse; the recipe lands `stale` with the reason. A
      masked value still refuses (the resource checks that itself).
    * `recheck/1` and `recheck_tenant/1`: the staleness worker. Run as
      the system actor; the outcome is written through `:record_check`.

  A save is validated and authorized before the check runs, so a caller
  who may not write, or a text over its cap, is answered at once and not
  after the tests.

  The pipeline is checked among the tenant's stored ones, so its test
  sees what a request would. A text named as a stored pipeline (a recipe
  saved from it) is checked as a change of that pipeline, whose stored
  tests then run too: checked as a new one, it would be a copy the check
  refuses, and the stored one would take its test's request first.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Mcp.PipelineTextTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.Recipes
  alias AlterneraProxy.SystemActor

  @doc """
  Checks a recipe's texts (`pipeline_text`, `tests_text`, atom or string
  keys) for `tenant_id` under `actor`: `:ok` when the pipeline reads and
  every test passes on it, or `{:error, message}` saying why not.
  """
  @spec check(map(), String.t(), term()) :: :ok | {:error, String.t()}
  def check(attrs, tenant_id, actor) do
    pipeline = field(attrs, :pipeline_text)
    tests = field(attrs, :tests_text)

    cond do
      not (is_binary(pipeline) and is_binary(tests)) ->
        {:error, "a recipe needs its pipeline text and the tests that prove it"}

      message = Recipe.masked_value_error(tests) ->
        {:error, message}

      true ->
        run_check(pipeline, tests, %{tenant: tenant_id, actor: actor})
    end
  end

  defp run_check(pipeline, tests, context) do
    arguments = %{text: pipeline, tests: tests, pipeline_id: stored_id(pipeline, context)}

    case PipelineTextTools.check(arguments, context) do
      {:ok, %{valid: true, tests_passed: true}} ->
        :ok

      {:ok, %{tests_passed: false, tests: results}} ->
        {:error, "Not every test of the recipe passes:\n" <> failing(results)}

      {:ok, _no_tests} ->
        {:error, "a recipe needs a test that passes on it, and none ran"}

      {:error, message} when is_binary(message) ->
        {:error, message}
    end
  end

  @doc """
  Checks `attrs` and creates the recipe in `tenant_id` under `actor`. A
  failing check refuses: `{:error, message}`. An error of the action
  (caps, a taken slug, policies) comes back as the action gave it, before
  the check runs.
  """
  @spec create(map(), String.t(), term()) :: {:ok, Recipe.t()} | {:error, term()}
  def create(attrs, tenant_id, actor) do
    changeset = create_changeset(attrs, tenant_id, actor, nil)

    with :ok <- ready(changeset, actor),
         :ok <- logged_check(attrs, tenant_id, actor, "create") do
      Ash.create(changeset)
    end
  end

  @doc """
  Updates `recipe` with `attrs` under `actor`, checking the texts it is
  left with when `attrs` change one of them. A failing check refuses.
  """
  @spec update(Recipe.t(), map(), term()) :: {:ok, Recipe.t()} | {:error, term()}
  def update(%Recipe{} = recipe, attrs, actor) do
    if texts_change?(recipe, attrs) do
      changeset = update_changeset(recipe, attrs, actor, %{checked: true, stale_reason: nil})

      with :ok <- ready(changeset, actor),
           :ok <- logged_check(merged(recipe, attrs), recipe.tenant_id, actor, "update") do
        Ash.update(changeset)
      end
    else
      recipe |> update_changeset(attrs, actor, %{}) |> Ash.update()
    end
  end

  @doc """
  An import's create: the check runs, and a recipe that fails it is
  created `stale` with the reason instead of refused.
  """
  @spec import_create(map(), String.t(), term()) :: {:ok, Recipe.t()} | {:error, term()}
  def import_create(attrs, tenant_id, actor) do
    with :ok <- ready(create_changeset(attrs, tenant_id, actor, nil), actor) do
      reason = stale_reason(attrs, tenant_id, actor)
      attrs |> create_changeset(tenant_id, actor, reason) |> Ash.create()
    end
  end

  @doc """
  An import's Replace of `recipe`: its fields become `attrs`, checked; a
  recipe that fails the check is kept `stale` with the reason.
  """
  @spec import_replace(Recipe.t(), map(), term()) :: {:ok, Recipe.t()} | {:error, term()}
  def import_replace(%Recipe{} = recipe, attrs, actor) do
    private = %{checked: true, stale_reason: nil}

    with :ok <- ready(update_changeset(recipe, attrs, actor, private), actor) do
      reason = stale_reason(merged(recipe, attrs), recipe.tenant_id, actor)

      recipe
      |> update_changeset(attrs, actor, %{private | stale_reason: reason})
      |> Ash.update()
    end
  end

  @doc """
  Re-runs the check of a stored recipe as the system actor and records
  its outcome (`stale`, `stale_reason`, `checked_at`) without a version.
  """
  @spec recheck(Recipe.t()) :: {:ok, Recipe.t()} | {:error, term()}
  def recheck(%Recipe{} = recipe) do
    reason = stale_reason(recipe, recipe.tenant_id, SystemActor.new())

    recipe
    |> Ash.Changeset.for_update(
      :record_check,
      %{stale: not is_nil(reason), stale_reason: reason, checked_at: DateTime.utc_now()},
      tenant: recipe.tenant_id,
      actor: SystemActor.new(),
      authorize?: false
    )
    |> Ash.update()
    |> case do
      {:ok, recipe} ->
        {:ok, recipe}

      {:error, error} ->
        Logger.error("Could not record the check of recipe #{recipe.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  `recheck/1` for every recipe of the tenant: how many were checked and
  how many are stale after it. A recipe whose outcome could not be
  written is logged and left as it was.
  """
  @spec recheck_tenant(String.t()) ::
          {:ok, %{checked: non_neg_integer(), stale: non_neg_integer()}} | {:error, term()}
  def recheck_tenant(tenant_id) do
    with {:ok, recipes} <- Recipes.list(tenant_id) do
      results = Enum.map(recipes, &recheck/1)

      {:ok,
       %{
         checked: Enum.count(results, &match?({:ok, _}, &1)),
         stale: Enum.count(results, &match?({:ok, %{stale: true}}, &1))
       }}
    end
  end

  defp create_changeset(attrs, tenant_id, actor, stale_reason) do
    Ash.Changeset.for_create(
      Recipe,
      :create,
      attrs |> Map.new() |> Map.put(:tenant_id, tenant_id),
      tenant: tenant_id,
      actor: actor,
      private_arguments: %{checked: true, stale_reason: stale_reason}
    )
  end

  defp update_changeset(recipe, attrs, actor, private) do
    Ash.Changeset.for_update(recipe, :update, attrs,
      tenant: recipe.tenant_id,
      actor: actor,
      private_arguments: private
    )
  end

  # The changeset's own errors and the policies, before the check runs.
  defp ready(%Ash.Changeset{valid?: false} = changeset, _actor),
    do: {:error, Ash.Error.to_error_class(changeset.errors, changeset: changeset)}

  defp ready(changeset, actor) do
    case Ash.can(changeset, actor, return_forbidden_error?: true, maybe_is: false) do
      {:ok, true} ->
        :ok

      {:ok, false, error} ->
        Logger.warning("Recipe save refused by its policies: #{Exception.message(error)}")
        {:error, Ash.Error.to_error_class(error)}

      {:error, error} ->
        Logger.error("Could not authorize a recipe save: #{inspect(error)}")
        {:error, error}
    end
  end

  defp logged_check(attrs, tenant_id, actor, what) do
    case check(attrs, tenant_id, actor) do
      :ok ->
        :ok

      {:error, message} ->
        Logger.warning("Recipe #{what} in tenant #{tenant_id} refused by its check: #{message}")
        {:error, message}
    end
  end

  # The reason an import's or the worker's recipe is stale, or nil.
  defp stale_reason(attrs, tenant_id, actor) do
    case check(attrs, tenant_id, actor) do
      :ok ->
        nil

      {:error, message} ->
        Logger.warning("Recipe in tenant #{tenant_id} kept stale: #{message}")
        message
    end
  end

  defp texts_change?(recipe, attrs) do
    Enum.any?([:pipeline_text, :tests_text], fn key ->
      value = field(attrs, key)
      not is_nil(value) and value != Map.get(recipe, key)
    end)
  end

  defp merged(recipe, attrs) do
    %{
      pipeline_text: field(attrs, :pipeline_text) || recipe.pipeline_text,
      tests_text: field(attrs, :tests_text) || recipe.tests_text
    }
  end

  defp field(%Recipe{} = recipe, key), do: Map.get(recipe, key)

  defp field(attrs, key) when is_map(attrs),
    do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  defp failing(results) do
    results
    |> Enum.reject(&(&1.outcome == :passed))
    |> Enum.map_join("\n", fn result ->
      reasons =
        case result do
          %{reason: reason} -> [reason]
          %{failures: failures} -> Enum.map(failures, &failure_line/1)
          _result -> []
        end

      Enum.join(["- #{result.name}: #{result.outcome}." | reasons], " ")
    end)
  end

  defp failure_line(%{type: type, reason: reason}) when is_binary(reason),
    do: "#{type}: #{reason}."

  defp failure_line(%{type: type} = failure),
    do: "#{type}: expected #{inspect(failure[:expected])}, got #{inspect(failure[:actual])}."

  # The id of the stored pipeline the text is named as, or nil.
  defp stored_id(text, context) do
    with [_line, name] <- Regex.run(~r/^name:[ \t]*(.*?)[ \t]*$/m, text),
         {:ok, [pipeline | _]} <- named(unquote_name(name), context) do
      to_string(pipeline.id)
    else
      _new -> nil
    end
  end

  defp named(name, context) do
    Pipeline
    |> Ash.Query.filter(name == ^name)
    |> Ash.Query.select([:id])
    |> Ash.read(actor: context.actor, tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        Logger.error("Could not find the pipeline a recipe is named as: #{inspect(error)}")
        {:error, error}
    end
  end

  defp unquote_name(name) do
    name
    |> String.trim()
    |> String.trim("\"")
    |> String.trim("'")
  end
end
