defmodule AlterneraProxyWeb.TenantShow.RecipesSection do
  @moduledoc """
  The tenant page's **Recipes** page, in its Assistant group: every recipe a model finds in
  this tenant (`AlterneraProxy.Pipelines.RecipeIndex`), from its three
  sources, in one list: the tenant's own (`Pipelines.Recipe`), the shipped
  ones and the installed plugins' (`use AlterneraProxy.Plugin, recipes:`).

    * **The table**: each recipe's title, source (this tenant, shipped, or
      the plugin's id), category, labels, status in words (a tenant's:
      "passes", or "stale: <reason>" after the nightly check failed it,
      sky and orange as `ObservatoryLive.StatusColours` pairs them; a
      shipped or plugin recipe is checked at build) and the size a model
      reads when it opens it: the bytes of `get_pipeline_guide`'s answer
      for its topic (`RecipeIndex.text/1` of the entry, JSON-encoded as
      the Context page measures it), with an estimate in tokens. A
      shipped recipe the tenant's replace (`RecipeIndex.shadowed/1`, the
      same slug) says so. Shipped and plugin recipes are read-only; **Edit
      a copy** opens the editor filled from one, and a copy saved under the
      same title is the one a model then finds.
    * **On**: every recipe, whatever its source, has a switch. A recipe
      turned off (`Assistant.ContextSwitch`, item `recipe:<slug>`) is no
      longer found, hinted or served (`RecipeIndex.disabled/1`); a tenant
      recipe turned off replaces its shipped twin no more.
    * **The editor**: title, description, category, labels (`name=value`,
      comma separated, as the shipped recipes write them) and the two
      texts, in the Text layouts' editor (`Components.YamlTextEditor`,
      whose textareas are the form's fields). **Check** runs the tests on
      the pipeline without saving (`Mcp.RecipeCheck.check/3`); **Save**
      runs them again and saves only when they pass
      (`RecipeCheck.create/3`, `update/3`). A refusal is logged and shown:
      a field's under the field, a failing check in a callout.
    * **Try a search**: the three entries `RecipeIndex.search/2` gives a
      model for some words in this tenant, the tenant's own and the shipped.
    * **History**: the recipe's kept versions (`Recipe.Version`), in
      `Components.VersionHistory`, without Restore: a restore would write
      the texts without the check every save of them runs.

  Tenant admins (and super admins with `:super_admin_bypass`) write; anyone
  else reads the table, the search and the history. A save or a delete acts
  as the current user, whose policies are the authorization.

  `recipe_from` (`%{pipeline_id: id, ref: ref}`, from the page's
  `recipe_from` URL parameter, which the pipelines list's **Save as
  recipe** sets) opens the editor filled from a stored pipeline: its text
  and its stored tests, as `get_pipeline_text` gives them
  (`Mcp.PipelineTextTools.get/2`), once per `ref`.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.Components.YamlTextEditor, only: [yaml_text_editor: 1]
  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Mcp.ContextReport
  alias AlterneraProxy.Mcp.PipelineTextTools
  alias AlterneraProxy.Mcp.RecipeCheck
  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxyWeb.Components.VersionHistory
  alias AlterneraProxyWeb.PipelinesLive.Editor.TextMode
  alias AlterneraProxyWeb.TenantShow.ContextSection

  @fields ~w(title description category labels pipeline_text tests_text)

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:recipes, [])
     |> assign(:rows, [])
     |> assign(:shipped_count, 0)
     |> assign(:plugin_count, 0)
     |> assign(:sizes, %{})
     |> assign(:load_error, nil)
     |> assign(:editor, nil)
     |> assign(:recipe_from_ref, nil)
     |> assign(:history_recipe, nil)
     |> assign(:search_form, to_form(%{"words" => ""}, as: :search))
     |> assign(:search_results, nil)
     |> assign(:max_per_tenant, Recipe.max_per_tenant())
     |> assign(:max_pipeline_bytes, Recipe.max_pipeline_bytes())
     |> assign(:max_tests_bytes, Recipe.max_tests_bytes())
     |> assign(:categories, Enum.map(Recipe.categories(), &{label(&1), Atom.to_string(&1)}))}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)

    socket =
      if socket.assigns.tenant_id == tenant.id do
        socket
      else
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:can_edit?, can_edit?(current_user, assigns[:is_tenant_admin] == true))
        |> assign(:history?, AlterneraProxy.Licensing.feature_enabled?(:version_history))
        |> assign(:editor, nil)
        |> assign(:history_recipe, nil)
        |> assign(:search_results, nil)
        |> load_recipes()
      end

    {:ok, take_recipe_from(socket, assigns[:recipe_from])}
  end

  ## Events

  @impl true
  def handle_event("new", _params, socket) do
    with_edit_rights(socket, "open a new recipe", fn ->
      {:noreply, open_editor(socket, nil, blank_params(), nil)}
    end)
  end

  def handle_event("edit", %{"id" => id}, socket) do
    with_edit_rights(socket, "edit recipe #{id}", fn ->
      case Enum.find(socket.assigns.recipes, &(&1.id == id)) do
        nil ->
          Logger.warning("[TenantShow.RecipesSection] edit of an unknown recipe #{inspect(id)}")
          {:noreply, notify(socket, {:error, "That recipe is gone; the list is read again."})}

        recipe ->
          {:noreply,
           open_editor(socket, recipe, recipe_params(recipe), recipe.source_pipeline_id)}
      end
    end)
  end

  def handle_event("close_editor", _params, socket) do
    {:noreply, assign(socket, :editor, nil)}
  end

  # A recipe's switch: off (a row of `Assistant.ContextSwitch`) or back on.
  def handle_event("toggle_recipe", %{"slug" => slug} = params, socket) do
    with_edit_rights(socket, "switch recipe #{slug}", fn ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns
      item = "recipe:" <> slug

      {verb, result} =
        if ContextOverrides.enabled?(tenant_id, item),
          do: {"off", ContextOverrides.disable(tenant_id, item, user)},
          else: {"on", ContextOverrides.enable(tenant_id, item, user)}

      case result do
        {:error, error} ->
          Logger.error(
            "[TenantShow.RecipesSection] recipe #{slug} of tenant #{tenant_id} not turned " <>
              "#{verb} for #{user.id}: #{inspect(error)}"
          )

          {:noreply,
           notify(
             socket,
             {:error, "The recipe was not turned #{verb}: #{ErrorMessage.human(error)}"}
           )}

        _ok ->
          Logger.info(
            "[TenantShow.RecipesSection] recipe #{slug} of tenant #{tenant_id} turned #{verb} by #{user.id}"
          )

          name = Map.get(params, "title", slug)

          message =
            if verb == "off",
              do: "#{name} turned off: a model no longer finds this recipe in this tenant.",
              else: "#{name} turned back on."

          {:noreply, socket |> load_recipes() |> notify({:success, message})}
      end
    end)
  end

  # A shipped or plugin recipe as a starting point (Edit a copy): the
  # editor filled from its texts. Saved under the same title, the copy
  # replaces it for this tenant's models (`RecipeIndex.shadowed/1`).
  def handle_event("copy", %{"slug" => slug}, socket) do
    with_edit_rights(socket, "copy recipe #{slug}", fn ->
      case RecipeIndex.fetch(slug) do
        nil ->
          Logger.warning("[TenantShow.RecipesSection] copy of an unknown recipe #{inspect(slug)}")
          {:noreply, notify(socket, {:error, "That recipe is not shipped here."})}

        entry ->
          {params, note} = copy_params(entry)
          {:noreply, open_editor(socket, nil, params, nil, note)}
      end
    end)
  end

  def handle_event("validate", %{"recipe" => params}, socket) do
    {:noreply, update_params(socket, params)}
  end

  # The two editors' own changes (the YamlText hook, 400 ms after the
  # last keystroke): only the counters and the check's freshness follow
  # them; the form's submit posts the texts themselves.
  def handle_event("recipe_pipeline_change", %{"text" => text}, socket) do
    {:noreply, update_params(socket, %{"pipeline_text" => text})}
  end

  def handle_event("recipe_tests_change", %{"text" => text}, socket) do
    {:noreply, update_params(socket, %{"tests_text" => text})}
  end

  # What completion and hover offer for a pipeline (the pipeline editor's
  # Text layout's); the tests editor goes without.
  def handle_event("recipe_pipeline_open", _params, socket) do
    case socket.assigns.editor do
      nil ->
        {:noreply, socket}

      editor ->
        {:noreply,
         push_event(socket, "recipe_pipeline:schema", %{
           id: pipeline_editor_id(editor),
           schema: TextMode.schema(%{call_targets: []})
         })}
    end
  end

  def handle_event(event, _params, socket)
      when event in ~w(recipe_tests_open recipe_pipeline_suggest recipe_tests_suggest) do
    {:noreply, socket}
  end

  def handle_event("submit", %{"recipe" => params} = all, socket) do
    socket = update_params(socket, params)

    with_edit_rights(socket, "save a recipe", fn ->
      case all["intent"] do
        "check" -> {:noreply, run_check(socket)}
        _save -> {:noreply, save(socket)}
      end
    end)
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with_edit_rights(socket, "delete recipe #{id}", fn ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns

      case Enum.find(socket.assigns.recipes, &(&1.id == id)) do
        nil ->
          Logger.warning("[TenantShow.RecipesSection] delete of an unknown recipe #{inspect(id)}")
          {:noreply, load_recipes(socket)}

        recipe ->
          case Recipe.delete_recipe(recipe, actor: user, tenant: tenant_id) do
            :ok ->
              Logger.info(
                "[TenantShow.RecipesSection] recipe #{id} of tenant #{tenant_id} deleted by #{user.id}"
              )

              {:noreply,
               socket
               |> close_if_open(id)
               |> notify({:success, "Recipe deleted"})
               |> load_recipes()}

            {:error, error} ->
              Logger.error(
                "[TenantShow.RecipesSection] recipe #{id} of tenant #{tenant_id} not deleted " <>
                  "for #{user.id}: #{inspect(error)}"
              )

              {:noreply,
               notify(
                 socket,
                 {:error, "The recipe was not deleted: #{ErrorMessage.human(error)}"}
               )}
          end
      end
    end)
  end

  def handle_event("history", %{"id" => id}, socket) do
    open =
      case socket.assigns.history_recipe do
        %{id: ^id} -> nil
        _other -> Enum.find(socket.assigns.recipes, &(&1.id == id))
      end

    {:noreply, assign(socket, :history_recipe, open)}
  end

  def handle_event("close_history", _params, socket) do
    {:noreply, assign(socket, :history_recipe, nil)}
  end

  def handle_event("search", %{"search" => %{"words" => words}}, socket) do
    results =
      if String.trim(words) == "",
        do: nil,
        else: RecipeIndex.search(words, tenant_id: socket.assigns.tenant_id)

    {:noreply,
     socket
     |> assign(:search_form, to_form(%{"words" => words}, as: :search))
     |> assign(:search_results, results)}
  end

  ## The list

  defp load_recipes(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Recipe.list_recipes(actor: user, tenant: tenant_id) do
      {:ok, recipes} ->
        recipes = Enum.sort_by(recipes, &String.downcase(&1.title))
        shipped = RecipeIndex.entries()

        socket
        |> assign(:recipes, recipes)
        |> assign(:rows, rows(recipes, shipped, tenant_id))
        |> assign(:shipped_count, Enum.count(shipped, &(&1.source == :shipped)))
        |> assign(:plugin_count, Enum.count(shipped, &(&1.source == :plugin)))
        |> assign(:sizes, Map.new(recipes, &{&1.id, read_bytes(RecipeIndex.entry(&1))}))
        |> assign(:load_error, nil)

      {:error, error} ->
        Logger.error(
          "[TenantShow.RecipesSection] recipes of tenant #{tenant_id} not read for " <>
            "#{user.id}: #{inspect(error)}"
        )

        socket
        |> assign(:recipes, [])
        |> assign(:rows, rows([], RecipeIndex.entries(), tenant_id))
        |> assign(:sizes, %{})
        |> assign(
          :load_error,
          "The tenant's recipes could not be read: #{ErrorMessage.human(error)}"
        )
    end
  end

  # One list: the tenant's own first (the house way), then the shipped,
  # then the plugins', each with the source a model is told and the size
  # it reads. A shipped recipe a tenant's replaces (the same slug) is
  # marked; a plugin's slug carries the plugin's id, so none replaces it.
  # Each row says whether the tenant has it on; one of the tenant's that
  # is off replaces nothing.
  defp rows(recipes, shipped, tenant_id) do
    off = RecipeIndex.disabled(tenant_id)

    shadowing =
      for recipe <- recipes,
          not MapSet.member?(off, "tenant/" <> recipe.slug),
          into: MapSet.new(),
          do: recipe.slug

    own =
      for recipe <- recipes do
        %{
          id: "recipe-#{recipe.id}",
          source: :tenant,
          plugin: nil,
          slug: "tenant/" <> recipe.slug,
          title: recipe.title,
          description: recipe.description,
          category: label(recipe.category),
          labels: recipe.labels || %{},
          stale: recipe.stale,
          stale_reason: recipe.stale_reason,
          bytes: read_bytes(RecipeIndex.entry(recipe)),
          replaced?: false,
          enabled?: not MapSet.member?(off, "tenant/" <> recipe.slug),
          recipe: recipe
        }
      end

    rest =
      for entry <- shipped do
        %{
          id: "recipe-shipped-" <> String.replace(entry.slug, ~r/[^A-Za-z0-9_-]/, "-"),
          source: entry.source,
          plugin: entry.plugin,
          slug: entry.slug,
          title: entry.title,
          description: entry.description,
          category: String.capitalize(entry.category || "other"),
          labels: entry.labels,
          stale: false,
          stale_reason: nil,
          bytes: read_bytes(entry),
          replaced?: entry.source == :shipped and MapSet.member?(shadowing, entry.slug),
          enabled?: not MapSet.member?(off, entry.slug),
          recipe: nil
        }
      end

    own ++ rest
  end

  # What a model reads when it opens the recipe: `get_pipeline_guide`'s
  # answer for its topic, as a tool result carries it (JSON), measured as
  # `ContextReport` measures a guide topic.
  defp read_bytes(entry), do: entry |> RecipeIndex.text() |> Jason.encode!() |> byte_size()

  # The editor's params from a shipped or plugin recipe: its title,
  # description, category, labels and its two YAML blocks. A recipe with a
  # private helper (three blocks) copies the caller and the tests; the
  # helper is named, to save first.
  defp copy_params(entry) do
    blocks = Regex.scan(~r/```yaml\n(.*?)```/s, entry.text, capture: :all_but_first)
    blocks = List.flatten(blocks)

    {pipeline, tests, note} =
      case blocks do
        [pipeline, tests] ->
          {pipeline, tests, nil}

        [_helper, pipeline, tests] ->
          {pipeline, tests,
           "This recipe has a private helper pipeline, which a recipe here cannot hold: save " <>
             "the helper first (the first pipeline of get_pipeline_guide topic " <>
             "recipe:#{entry.slug}), then this one, which calls it."}

        _other ->
          {"", "", "The recipe's texts could not be read; write them here."}
      end

    params = %{
      "title" => String.slice(entry.title, 0, 80),
      "description" => String.slice(entry.description, 0, 200),
      "category" =>
        if(entry.category in Enum.map(Recipe.categories(), &Atom.to_string/1),
          do: entry.category,
          else: "other"
        ),
      "labels" => labels_text(entry.labels),
      "pipeline_text" => pipeline,
      "tests_text" => tests
    }

    {params, note}
  end

  ## The editor

  defp blank_params do
    %{
      "title" => "",
      "description" => "",
      "category" => "other",
      "labels" => "",
      "pipeline_text" => "",
      "tests_text" => ""
    }
  end

  defp recipe_params(recipe) do
    %{
      "title" => recipe.title,
      "description" => recipe.description,
      "category" => to_string(recipe.category),
      "labels" => labels_text(recipe.labels),
      "pipeline_text" => recipe.pipeline_text,
      "tests_text" => recipe.tests_text
    }
  end

  # `recipe` is nil for a new one; `source` the pipeline it comes from.
  defp open_editor(socket, recipe, params, source, error \\ nil) do
    editor = %{
      recipe: recipe,
      source_pipeline_id: source,
      ref: System.unique_integer([:positive]),
      params: params,
      errors: [],
      check: nil,
      error: error
    }

    socket
    |> assign(:editor, editor)
    |> assign(:history_recipe, nil)
    |> assign_form()
  end

  defp update_params(%{assigns: %{editor: nil}} = socket, _params), do: socket

  defp update_params(socket, params) do
    editor = socket.assigns.editor
    params = Map.merge(editor.params, Map.take(params, @fields))

    # A check speaks for the texts it ran on, not for others.
    check =
      if Map.take(params, ~w(pipeline_text tests_text)) ==
           Map.take(editor.params, ~w(pipeline_text tests_text)),
         do: editor.check,
         else: nil

    socket
    |> assign(:editor, %{editor | params: params, check: check})
    |> assign_form()
  end

  defp assign_form(socket) do
    editor = socket.assigns.editor
    params = editor.params

    socket
    |> assign(:form, to_form(params, as: :recipe, errors: editor.errors))
    |> assign(:pipeline_bytes, byte_size(params["pipeline_text"] || ""))
    |> assign(:tests_bytes, byte_size(params["tests_text"] || ""))
  end

  defp run_check(socket) do
    %{editor: editor, tenant_id: tenant_id, current_user: user} = socket.assigns

    check =
      case RecipeCheck.check(text_attrs(editor.params), tenant_id, user) do
        :ok ->
          :passed

        {:error, message} ->
          Logger.warning(
            "[TenantShow.RecipesSection] recipe check in tenant #{tenant_id} for #{user.id} " <>
              "failed: #{message}"
          )

          {:failed, message}
      end

    assign(socket, :editor, %{editor | check: check, error: nil})
  end

  defp save(socket) do
    %{editor: editor, tenant_id: tenant_id, current_user: user} = socket.assigns

    case attrs(editor) do
      {:ok, attrs} ->
        editor.recipe
        |> write(attrs, tenant_id, user)
        |> saved(socket)

      {:error, field_errors} ->
        Logger.warning(
          "[TenantShow.RecipesSection] recipe form in tenant #{tenant_id} refused before " <>
            "saving: #{inspect(field_errors)}"
        )

        socket
        |> assign(:editor, %{editor | errors: field_errors, error: nil})
        |> assign_form()
    end
  end

  defp write(nil, attrs, tenant_id, user), do: RecipeCheck.create(attrs, tenant_id, user)
  defp write(recipe, attrs, _tenant_id, user), do: RecipeCheck.update(recipe, attrs, user)

  defp saved({:ok, recipe}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    Logger.info(
      "[TenantShow.RecipesSection] recipe #{recipe.id} (#{recipe.slug}) of tenant " <>
        "#{tenant_id} saved by #{user.id}"
    )

    socket
    |> assign(:editor, nil)
    |> notify({:success, "Recipe saved: tenant/#{recipe.slug}"})
    |> load_recipes()
  end

  # A failing check comes back as its message; anything else is the
  # action's error (a cap, a taken slug, a masked value, a denial).
  defp saved({:error, message}, socket) when is_binary(message) do
    log_refusal(socket, message)
    editor = socket.assigns.editor

    socket
    |> assign(:editor, %{editor | check: {:failed, message}, errors: [], error: nil})
    |> assign_form()
  end

  defp saved({:error, error}, socket) do
    log_refusal(socket, inspect(error))
    {field_errors, other} = split_errors(error)
    editor = socket.assigns.editor

    socket
    |> assign(:editor, %{editor | errors: field_errors, error: other})
    |> assign_form()
  end

  defp log_refusal(socket, what) do
    %{editor: editor, tenant_id: tenant_id, current_user: user} = socket.assigns
    target = if editor.recipe, do: "recipe #{editor.recipe.id}", else: "a new recipe"

    Logger.error(
      "[TenantShow.RecipesSection] #{target} of tenant #{tenant_id} not saved for " <>
        "#{user.id}: #{what}"
    )
  end

  # The form's params as the resource's attributes, or the fields' errors.
  defp attrs(editor) do
    params = editor.params

    with {:ok, category} <- category(params["category"]),
         {:ok, labels} <- parse_labels(params["labels"] || "") do
      attrs =
        %{
          title: params["title"],
          description: params["description"],
          category: category,
          labels: labels,
          pipeline_text: params["pipeline_text"],
          tests_text: params["tests_text"]
        }

      {:ok,
       if(editor.source_pipeline_id && is_nil(editor.recipe),
         do: Map.put(attrs, :source_pipeline_id, editor.source_pipeline_id),
         else: attrs
       )}
    end
  end

  defp text_attrs(params),
    do: %{pipeline_text: params["pipeline_text"], tests_text: params["tests_text"]}

  defp category(value) do
    case Enum.find(Recipe.categories(), &(Atom.to_string(&1) == value)) do
      nil -> {:error, [category: {"is not one of the categories", []}]}
      category -> {:ok, category}
    end
  end

  @doc """
  Labels as the form writes them, `name=value` pairs separated by commas
  or lines, as a map; `{:error, field_errors}` naming the first that is
  not one.
  """
  @spec parse_labels(String.t()) :: {:ok, map()} | {:error, keyword()}
  def parse_labels(text) do
    text
    |> String.split([",", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, %{}}, fn pair, {:ok, acc} ->
      case pair |> String.split("=", parts: 2) |> Enum.map(&String.trim/1) do
        [name, value] when name != "" ->
          {:cont, {:ok, Map.put(acc, name, value)}}

        _not_a_pair ->
          {:halt,
           {:error,
            [labels: {"write each label as name=value (#{inspect(pair)} is not one)", []}]}}
      end
    end)
  end

  @doc "A recipe's labels as the form writes them, by name."
  @spec labels_text(map() | nil) :: String.t()
  def labels_text(labels) do
    labels
    |> Kernel.||(%{})
    |> Enum.sort_by(fn {name, _value} -> to_string(name) end)
    |> Enum.map_join(", ", fn {name, value} -> "#{name}=#{value}" end)
  end

  # The fields' errors under the fields (the texts' under their editors),
  # and one sentence for the rest (a denial, the cap on recipes).
  defp split_errors(%Ash.Error.Invalid{errors: errors}) do
    {fields, rest} = Enum.split_with(errors, &(error_field(&1) != nil))

    field_errors =
      Enum.map(fields, &{error_field(&1), {ErrorMessage.field_message(&1), []}})

    other =
      case rest do
        [] -> nil
        rest -> Enum.map_join(rest, "; ", &ErrorMessage.human/1)
      end

    {field_errors, other}
  end

  defp split_errors(error), do: {[], ErrorMessage.human(error)}

  @form_fields [:title, :description, :category, :labels, :pipeline_text, :tests_text]

  defp error_field(%{field: field}) when field in @form_fields, do: field
  defp error_field(%{fields: [field | _]}) when field in @form_fields, do: field
  defp error_field(_error), do: nil

  ## Save as recipe

  defp take_recipe_from(socket, %{pipeline_id: id, ref: ref})
       when ref != socket.assigns.recipe_from_ref do
    socket = assign(socket, :recipe_from_ref, ref)

    if socket.assigns.can_edit? do
      open_from_pipeline(socket, id)
    else
      Logger.warning(
        "[TenantShow.RecipesSection] Save as recipe from pipeline #{inspect(id)} refused for " <>
          "#{socket.assigns.current_user.id}: not a tenant admin"
      )

      notify(socket, {:error, "Only a tenant admin saves recipes."})
    end
  end

  defp take_recipe_from(socket, _recipe_from), do: socket

  defp open_from_pipeline(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %{text: text, tests: tests}} when is_binary(tests) and tests != "" <-
           PipelineTextTools.get(%{pipeline_id: id}, %{tenant: tenant_id, actor: user}) do
      params = %{
        blank_params()
        | "title" => text |> pipeline_name() |> String.slice(0, 80),
          "pipeline_text" => text,
          "tests_text" => tests
      }

      open_editor(socket, nil, params, id)
    else
      :error ->
        Logger.warning(
          "[TenantShow.RecipesSection] Save as recipe from a pipeline id that is none: " <>
            String.slice(inspect(id), 0, 100)
        )

        notify(socket, {:error, "That is not a pipeline of this tenant."})

      {:ok, _no_tests} ->
        Logger.warning(
          "[TenantShow.RecipesSection] Save as recipe from pipeline #{id} in tenant " <>
            "#{tenant_id}: it has no stored tests"
        )

        open_editor(
          socket,
          nil,
          blank_params(),
          nil,
          "The pipeline has no stored tests, and a recipe is kept only with tests that pass on it. Add tests to the pipeline first, or write the recipe here."
        )

      {:error, message} ->
        Logger.error(
          "[TenantShow.RecipesSection] Save as recipe could not read pipeline #{id} in " <>
            "tenant #{tenant_id}: #{inspect(message)}"
        )

        notify(socket, {:error, "The pipeline could not be read: #{message}"})
    end
  end

  defp pipeline_name(text) do
    case Regex.run(~r/^name:[ \t]*(.*?)[ \t]*$/m, text, capture: :all_but_first) do
      [name] -> name |> String.trim("\"") |> String.trim("'")
      nil -> ""
    end
  end

  ## Authorization

  defp can_edit?(user, tenant_admin?) do
    tenant_admin? or
      (user.is_super_admin == true and
         AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass))
  end

  defp with_edit_rights(socket, what, fun) do
    if socket.assigns.can_edit? do
      fun.()
    else
      Logger.warning(
        "[TenantShow.RecipesSection] #{what} refused for user #{socket.assigns.current_user.id} " <>
          "in tenant #{socket.assigns.tenant_id}: not a tenant admin"
      )

      {:noreply, socket}
    end
  end

  defp close_if_open(socket, id) do
    socket =
      case socket.assigns.history_recipe do
        %{id: ^id} -> assign(socket, :history_recipe, nil)
        _other -> socket
      end

    case socket.assigns.editor do
      %{recipe: %{id: ^id}} -> assign(socket, :editor, nil)
      _other -> socket
    end
  end

  defp notify(socket, msg) do
    send(self(), {:recipes_section_notify, msg})
    socket
  end

  ## Template helpers

  defp pipeline_editor_id(editor), do: "recipe-pipeline-text-#{editor.ref}"
  defp tests_editor_id(editor), do: "recipe-tests-text-#{editor.ref}"

  defp label(category), do: category |> Atom.to_string() |> String.capitalize()

  defp field_error(form, field) do
    case Keyword.get_values(form.errors, field) do
      [] -> nil
      [{message, _opts} | _] -> message
    end
  end

  defp tokens(bytes), do: ContextReport.tokens(bytes)

  defp delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  # The bytes of a text against its cap, in words when over.
  attr :id, :string, required: true
  attr :bytes, :integer, required: true
  attr :max, :integer, required: true

  defp byte_count(assigns) do
    ~H"""
    <p
      id={@id}
      class={[
        "mt-1 text-xs tabular-nums",
        if(@bytes > @max,
          do: "text-rose-600 dark:text-rose-400 font-medium",
          else: "text-gray-500 dark:text-gray-300"
        )
      ]}
    >
      {delimit(@bytes)} of {delimit(@max)} bytes<span :if={@bytes > @max}>, {delimit(@bytes - @max)} over the limit</span>
    </p>
    """
  end

  attr :id, :string, required: true
  attr :message, :string, default: nil

  defp text_error(assigns) do
    ~H"""
    <p :if={@message} id={@id} class="mt-1 text-sm text-rose-600 dark:text-rose-400">
      {@message}
    </p>
    """
  end
end
