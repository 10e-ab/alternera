defmodule AlterneraProxy.Resource.Verifiers.UI do
  @moduledoc """
  Rule 10: the `ui` section names what exists. A `cell` and a `field` name a
  public attribute, each at most once; a panel, an action, a view and a
  Workbench item each have an id of their own kind no other has, and no view
  is called `:table` or `:tree` (the Resources page's own views); an action
  gives exactly one of `run` and `handler`, an action that runs an Ash action
  declares no arguments of its own (it takes that action's), and the Ash
  action exists with a type that fits what it acts on: an update or a
  destroy for a record or a selection, a create or a generic action for the
  resource. Only a `handler` action may be `read_only`. `screen` is set once, in `ui` or in the section.

  Whether the modules named are components is checked where they are
  loaded: by the proxy at boot and by the UI contract kit.
  """

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Verifiers
  alias Spark.Dsl.Extension

  @rule "10 (ui)"

  @doc false
  def check(dsl, _identity) do
    ui = Info.ui(dsl)
    public = dsl |> Ash.Resource.Info.public_attributes() |> Enum.map(& &1.name)
    entities = Extension.get_entities(dsl, [:alternera_resource, :ui])

    problems =
      attribute_problems(entities, AlterneraProxy.Resource.Extension.Cell, :field, "cell", public) ++
        attribute_problems(
          entities,
          AlterneraProxy.Resource.Extension.Field,
          :attribute,
          "field",
          public
        ) ++
        duplicate_ids(ui.panels, "panel") ++
        duplicate_ids(ui.actions, "action") ++
        duplicate_ids(ui.views, "view") ++
        reserved_view_ids(ui.views) ++
        duplicate_ids(ui.workbench_items, "workbench_item") ++
        Enum.flat_map(ui.actions, &action_problems(dsl, &1)) ++
        screen_problems(dsl)

    case problems do
      [] -> :ok
      problems -> {:error, Verifiers.message(@rule, Enum.join(problems, "; "))}
    end
  end

  defp attribute_problems(entities, struct, key, kind, public) do
    names = for %{__struct__: ^struct} = entity <- entities, do: Map.fetch!(entity, key)

    unknown =
      for name <- Enum.uniq(names),
          name not in public,
          do: "#{kind} #{inspect(name)} is not a public attribute"

    twice =
      for name <- Enum.uniq(names -- Enum.uniq(names)),
          do: "#{kind} #{inspect(name)} is declared twice"

    unknown ++ twice
  end

  # The Resources page's own two views: a view by either name could never
  # be picked (`view=tree` is the tree) and would share its button's id.
  @reserved_views [:table, :tree]

  defp reserved_view_ids(views) do
    for %{id: id} <- views,
        id in @reserved_views,
        do: "view #{inspect(id)} is the Resources page's own; give the view another id"
  end

  defp duplicate_ids(entities, kind) do
    ids = Enum.map(entities, & &1.id)
    for id <- Enum.uniq(ids -- Enum.uniq(ids)), do: "#{kind} #{inspect(id)} is declared twice"
  end

  defp action_problems(_dsl, %{run: nil, handler: nil, id: id}),
    do: ["action #{inspect(id)} needs run: (an Ash action) or handler: (a module)"]

  defp action_problems(_dsl, %{run: run, handler: handler, id: id})
       when not is_nil(run) and not is_nil(handler),
       do: ["action #{inspect(id)} gives both run: and handler:; give one"]

  defp action_problems(_dsl, %{handler: handler}) when not is_nil(handler), do: []

  defp action_problems(dsl, %{run: run, on: on, id: id, arguments: arguments} = action) do
    # Every action `run:` names writes or may write: read_only is a
    # handler's promise, and on a run action it would offer a write to
    # viewers and skip the reload after it.
    read_only =
      if action.read_only,
        do: ["action #{inspect(id)} runs #{inspect(run)} and is read_only; only a handler can be"],
        else: []

    own_arguments =
      if arguments != [],
        do: [
          "action #{inspect(id)} runs #{inspect(run)} and declares arguments; it takes that action's"
        ],
        else: []

    fits =
      case Ash.Resource.Info.action(dsl, run) do
        nil ->
          ["action #{inspect(id)} runs #{inspect(run)}, which is not an action of the resource"]

        %{type: type} ->
          if type in allowed(on),
            do: [],
            else: [
              "action #{inspect(id)} on #{inspect(on)} runs #{inspect(run)}, a #{type} action; " <>
                "it takes #{Enum.map_join(allowed(on), " or ", &to_string/1)}"
            ]
      end

    read_only ++ own_arguments ++ fits
  end

  defp allowed(:resource), do: [:create, :action]
  defp allowed(_record_or_selection), do: [:update, :destroy]

  defp screen_problems(dsl) do
    in_ui = Extension.get_opt(dsl, [:alternera_resource, :ui], :screen, nil)
    in_section = Extension.get_opt(dsl, [:alternera_resource], :screen, nil)

    if in_ui && in_section,
      do: ["screen is set both in ui and in alternera_resource; set it once"],
      else: []
  end
end
