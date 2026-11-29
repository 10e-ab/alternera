defmodule AlterneraProxyWeb.PipelinesLive.OnErrorRaises do
  @moduledoc """
  On error's list of the errors that can arrive there, in both layouts
  that draw the steps: the Parallel cards (`Editor.Sections`, in On
  error's header) and the canvas (`FlowComponents`, in its On error
  section). The list comes from the draft as it stands
  (`Pipelines.Raises`): one row per error type with the status the client
  gets when nothing answers it and the steps that raise it, a **handled**
  badge on a type a choice in On error already names, a row for the
  steps that raise types of their own they do not name, and the types
  any step can fail with.

  **Add a Choice per error** (`switch_label/1`) appends to On error a
  choice with one branch per type not handled yet (`error` condition on
  the type, `equals`) and an empty Otherwise. Once On error holds a
  choice that switches on error types (`switch/1`: enabled, at its top
  level, every condition of its branches an `error` condition on the
  type), the button adds the branches for the new types to that choice
  instead, never removing one. Each type not handled yet also has a
  **+ branch** button of its own on its row, which adds the branch for
  that type alone (`only/2`; the click carries the type as
  `phx-value-type`): to that choice, or, before there is one, as a new
  choice holding just that branch. The Parallel editor changes its tree
  (`tree_change/2`, `Editor.Events`' `add_error_switch`), the canvas
  sends the session's operations (`ops/1`, `FlowEditing.add_error_switch/2`):
  either way an ordinary draft change. A read-only editor shows the list
  without the button.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.AlterneraButton, only: [alternera_button: 1]
  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_badge: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [fold_row: 1]

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Raises
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  @type summary :: %{
          types: [map()],
          others: [Raises.source()],
          any_step: [String.t()],
          missing: [String.t()],
          switch: %{index: non_neg_integer(), id: String.t() | nil} | nil
        }

  @doc """
  What the list shows of `pipeline` (section keys holding node lists, as
  `Pipelines.Raises` takes them): the types, each with `handled?`, the
  others, the any-step types, the types not handled yet (`missing`) and
  On error's error switch, if it has one (`switch/1`). `raises` is
  `Raises.of(pipeline)` when the caller has it already.
  """
  @spec summary(map(), map() | nil) :: summary()
  def summary(pipeline, raises \\ nil) when is_map(pipeline) do
    %{types: types, others: others} = raises || Raises.of(pipeline)
    handled = Raises.handled(pipeline)
    types = Enum.map(types, &Map.put(&1, :handled?, &1.type in handled))

    %{
      types: types,
      others: others,
      any_step: Raises.any_step(pipeline),
      missing: for(%{handled?: false, type: type} <- types, do: type),
      switch: switch(pipeline)
    }
  end

  @doc """
  On error's choice that switches on error types: the first enabled
  choice at its top level whose branches hold at least one condition and
  only `error` conditions on the type. `%{index, id}`, or nil.
  """
  @spec switch(map()) :: %{index: non_neg_integer(), id: String.t() | nil} | nil
  def switch(pipeline) do
    pipeline
    |> Flow.get(:on_error)
    |> Enum.with_index()
    |> Enum.find_value(fn {node, index} ->
      if is_map(node) and not Node.disabled?(node) and Node.type(node) == :choice and
           error_switch?(node),
         do: %{index: index, id: Node.id(node)}
    end)
  end

  defp error_switch?(node) do
    conditions =
      node
      |> field("branches")
      |> List.wrap()
      |> Enum.flat_map(fn
        branch when is_map(branch) -> List.wrap(field(branch, "when"))
        _other -> []
      end)

    conditions != [] and Enum.all?(conditions, &error_type_condition?/1)
  end

  defp error_type_condition?(%{"type" => "error"} = condition),
    do: Map.get(condition, "name", "type") == "type"

  defp error_type_condition?(_condition), do: false

  defp field(map, key), do: Map.get(map, key, Map.get(map, String.to_existing_atom(key)))

  @doc """
  `summary` narrowed to one type: `missing` holds `type` alone when it is
  among the types not handled yet, else nothing (a click on a row whose
  type a branch handles by now adds nothing). A nil `type` keeps every
  missing type, the list's own button.
  """
  @spec only(summary(), String.t() | nil) :: summary()
  def only(summary, nil), do: summary

  def only(%{missing: missing} = summary, type) when is_binary(type),
    do: %{summary | missing: Enum.filter(missing, &(&1 == type))}

  @doc "The condition a branch for `type` holds: the error's type equals it."
  @spec condition(String.t()) :: map()
  def condition(type),
    do: %{"type" => "error", "name" => "type", "operator" => "equals", "value" => type}

  @doc "A new choice in its stored form: a branch per type and an empty Otherwise."
  @spec choice([String.t()]) :: map()
  def choice(types),
    do: %{
      "type" => "choice",
      "branches" => Enum.map(types, &%{"when" => [condition(&1)], "steps" => []}),
      "otherwise" => []
    }

  @doc "The button's label: a new choice, or the branches for the new types."
  @spec switch_label(summary()) :: String.t()
  def switch_label(%{switch: nil}), do: "Add a Choice per error"
  def switch_label(%{missing: [_one]}), do: "Add a branch for 1 new error"
  def switch_label(%{missing: missing}), do: "Add branches for #{length(missing)} new errors"

  @doc """
  The editor's tree with the switch added (`summary` is the tree's own,
  from its stored form): a new choice at the end of On error, or the new
  branches at the end of its switch. `{:ok, sections, node_key}`, or
  `:none` when every type has its branch.
  """
  @spec tree_change(EditorTree.sections(), summary()) ::
          {:ok, EditorTree.sections(), String.t()} | :none
  def tree_change(_sections, %{missing: []}), do: :none

  def tree_change(sections, %{missing: missing, switch: nil}) do
    branches = Enum.map(missing, &EditorTree.new_branch(condition(&1)))

    node =
      :choice
      |> EditorTree.new_container("", nil)
      |> Map.merge(%{branches: branches, otherwise: []})

    on_error = Map.get(sections, "on_error", [])
    {:ok, EditorTree.insert(sections, "on_error", length(on_error), node), node.key}
  end

  def tree_change(sections, %{missing: missing, switch: %{index: index}}) do
    case Enum.at(Map.get(sections, "on_error", []), index) do
      %{kind: :choice, key: key} ->
        branches = Enum.map(missing, &EditorTree.new_branch(condition(&1)))

        sections =
          EditorTree.update_node(sections, key, fn choice ->
            %{choice | branches: choice.branches ++ branches}
          end)

        {:ok, sections, key}

      _other ->
        :none
    end
  end

  @doc """
  The editing session's operations that add the switch to the draft's
  document `doc` (`Editing.Document`): an `insert_node` of a new choice,
  or an `add_branch` and an `add_condition` per new type on its switch,
  the editing ids given from the document's counter so the condition
  names its branch. `type` narrows it to that one type (`only/2`).
  `{:error, message}` when there is nothing to add.
  """
  @spec ops(map(), String.t() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def ops(doc, type \\ nil) do
    case doc |> summary() |> only(type) do
      %{missing: []} when is_binary(type) ->
        {:error, "The error #{type} has its branch already."}

      %{missing: []} ->
        {:error, "Every error listed has its branch already."}

      %{missing: missing, switch: nil} ->
        {:ok,
         [
           %{
             "type" => "insert_node",
             "list" => "on_error",
             "index" => length(Flow.get(doc, :on_error)),
             "node" => choice(missing)
           }
         ]}

      %{missing: missing, switch: %{id: id}} when is_binary(id) ->
        seq = Map.get(doc, "_seq") || 0

        ops =
          missing
          |> Enum.with_index()
          |> Enum.flat_map(fn {type, index} ->
            branch = "b-#{seq + 2 * index + 1}"

            [
              %{"type" => "add_branch", "id" => id, "branch" => branch},
              %{
                "type" => "add_condition",
                "owner" => branch,
                "condition" => Map.put(condition(type), "_eid", "cond-#{seq + 2 * index + 2}")
              }
            ]
          end)

        {:ok, ops}

      %{switch: _no_id} ->
        {:error, "On error's choice has no id to add branches to."}
    end
  end

  @doc """
  The list. A step's ids go by its path (`-from-<path>`, `-others-<path>`,
  the path as `EditorTree.dom/1` writes it): a draft may hold an id twice.
  `source_attrs` turns a step that raises (`%{id, path,
  plugin}`) into the attributes of the button that brings it into view,
  or nil to show it as text; `switch_attrs` are the attributes of the
  Add button, nil for a read-only editor (no button). A row's **+ branch**
  button takes the same attributes plus `phx-value-type`.
  """
  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :source_attrs, :any, default: nil, doc: "fn source -> attribute list | nil"
  attr :switch_attrs, :list, default: nil
  attr :open, :boolean, default: false, doc: "whether the list starts open"

  attr :single_line, :boolean,
    default: false,
    doc:
      "the canvas's grid: a column each for the type, its status, the steps that raise it and the + branch button"

  attr :class, :any, default: nil

  def raises_list(assigns) do
    ~H"""
    <div
      id={@id}
      class={["text-left", @class]}
      data-types={Enum.map_join(@summary.types, " ", & &1.type)}
    >
      <.fold_row
        id={@id <> "-fold"}
        open={@open}
        label="Errors that reach here"
        detail={detail(@summary)}
      >
        <:trailing>
          <.alternera_button
            :if={@switch_attrs && @summary.missing != []}
            id={@id <> "-switch"}
            variant="secondary"
            size="xs"
            title="A choice in On error with a branch for each error not handled yet; you add the steps"
            {@switch_attrs}
          >
            {switch_label(@summary)}
          </.alternera_button>
        </:trailing>
        <%!-- On the canvas a grid: a column each for the type, its
           status, the steps that raise it and the row's action, so the
           rows line up and the + branch buttons stand in one column
           instead of breaking the lines they sit on. --%>
        <.raises_grid
          :if={@single_line}
          id={@id}
          summary={@summary}
          source_attrs={@source_attrs}
          switch_attrs={@switch_attrs}
        />
        <ul :if={not @single_line} class="space-y-1 text-xs text-gray-700 dark:text-gray-200">
          <li
            :if={@summary.types == []}
            id={@id <> "-none"}
            class="text-gray-500 dark:text-gray-400"
          >
            No step names an error that reaches here.
          </li>
          <li
            :for={entry <- @summary.types}
            id={"#{@id}-type-#{EditorTree.dom(entry.type)}"}
            data-handled={to_string(entry.handled?)}
            class="flex flex-wrap items-center gap-x-1.5 gap-y-0.5"
          >
            <span class="inline-flex items-center gap-x-1.5">
              <code class="font-mono font-medium">{entry.type}</code>
              <span
                class="text-gray-500 dark:text-gray-400"
                title="What the client gets when nothing here answers it"
              >
                → {entry.status}
              </span>
              <button
                :if={@switch_attrs && not entry.handled?}
                type="button"
                id={"#{@id}-type-#{EditorTree.dom(entry.type)}-add"}
                class="alternera-btn alternera-btn-outline alternera-btn-xs"
                phx-value-type={entry.type}
                title={row_add_title(@summary, entry.type)}
                data-palette-label={"On error: add a branch for #{entry.type}"}
                {@switch_attrs}
              >
                + branch
              </button>
              <.alternera_badge
                :if={entry.handled?}
                id={"#{@id}-type-#{EditorTree.dom(entry.type)}-handled"}
                color="sky"
                variant="small"
                title="A choice in On error has a branch for it"
              >
                handled
              </.alternera_badge>
            </span>
            <span class="inline-flex flex-wrap items-center gap-x-1.5 gap-y-0.5">
              <%!-- "from" stays on the line of the first step it names --%>
              <span class="inline-flex items-center gap-x-1.5 whitespace-nowrap">
                <span class="text-gray-500 dark:text-gray-400">from</span>
                <.source
                  :for={source <- Enum.take(entry.from, 1)}
                  id={"#{@id}-type-#{EditorTree.dom(entry.type)}-from-#{EditorTree.dom(source.path)}"}
                  source={source}
                  attrs={@source_attrs && @source_attrs.(source)}
                />
              </span>
              <.source
                :for={source <- Enum.drop(entry.from, 1)}
                id={"#{@id}-type-#{EditorTree.dom(entry.type)}-from-#{EditorTree.dom(source.path)}"}
                source={source}
                attrs={@source_attrs && @source_attrs.(source)}
              />
            </span>
          </li>
          <li
            :if={@summary.others != []}
            id={@id <> "-others"}
            class="flex flex-wrap items-center gap-x-1.5 gap-y-0.5"
          >
            <span>May also raise types of their own:</span>
            <.source
              :for={source <- @summary.others}
              id={"#{@id}-others-#{EditorTree.dom(source.path)}"}
              source={source}
              attrs={@source_attrs && @source_attrs.(source)}
            />
          </li>
          <li id={@id <> "-any"} class="text-gray-500 dark:text-gray-400">
            Any step: <span class="font-mono">{Enum.join(@summary.any_step, ", ")}</span>
          </li>
        </ul>
      </.fold_row>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :source_attrs, :any, default: nil
  attr :switch_attrs, :list, default: nil

  defp raises_grid(assigns) do
    ~H"""
    <div class="space-y-1.5 text-xs text-gray-700 dark:text-gray-200">
      <p :if={@summary.types == []} id={@id <> "-none"} class="text-gray-500 dark:text-gray-400">
        No step names an error that reaches here.
      </p>
      <div
        :if={@summary.types != []}
        class="grid grid-cols-[max-content_minmax(3rem,8rem)_minmax(0,1fr)_max-content] items-baseline gap-x-3 gap-y-1"
      >
        <span class="text-[11px] font-medium text-gray-500 dark:text-gray-400">Error</span>
        <span class="text-[11px] font-medium text-gray-500 dark:text-gray-400">Status</span>
        <span class="text-[11px] font-medium text-gray-500 dark:text-gray-400">Raised by</span>
        <span></span>
        <div
          :for={entry <- @summary.types}
          id={"#{@id}-type-#{EditorTree.dom(entry.type)}"}
          data-handled={to_string(entry.handled?)}
          class="contents"
        >
          <code class="font-mono font-medium whitespace-nowrap">{entry.type}</code>
          <span
            class="text-gray-500 dark:text-gray-400"
            title="What the client gets when nothing here answers it"
          >
            {entry.status}
          </span>
          <span class="flex flex-wrap gap-x-1.5">
            <.source
              :for={source <- entry.from}
              id={"#{@id}-type-#{EditorTree.dom(entry.type)}-from-#{EditorTree.dom(source.path)}"}
              source={source}
              attrs={@source_attrs && @source_attrs.(source)}
            />
          </span>
          <span class="justify-self-end">
            <button
              :if={@switch_attrs && not entry.handled?}
              type="button"
              id={"#{@id}-type-#{EditorTree.dom(entry.type)}-add"}
              class="alternera-btn alternera-btn-outline alternera-btn-xs whitespace-nowrap"
              phx-value-type={entry.type}
              title={row_add_title(@summary, entry.type)}
              data-palette-label={"On error: add a branch for #{entry.type}"}
              {@switch_attrs}
            >
              + branch
            </button>
            <.alternera_badge
              :if={entry.handled?}
              id={"#{@id}-type-#{EditorTree.dom(entry.type)}-handled"}
              color="sky"
              variant="small"
              title="A choice in On error has a branch for it"
            >
              handled
            </.alternera_badge>
          </span>
        </div>
      </div>
      <p
        :if={@summary.others != []}
        id={@id <> "-others"}
        class="flex flex-wrap items-center gap-x-1.5 gap-y-0.5"
      >
        <span>May also raise types of their own:</span>
        <.source
          :for={source <- @summary.others}
          id={"#{@id}-others-#{EditorTree.dom(source.path)}"}
          source={source}
          attrs={@source_attrs && @source_attrs.(source)}
        />
      </p>
      <p id={@id <> "-any"} class="text-gray-500 dark:text-gray-400">
        Any step: <span class="font-mono">{Enum.join(@summary.any_step, ", ")}</span>
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :source, :map, required: true
  attr :attrs, :list, default: nil

  defp source(%{attrs: nil} = assigns) do
    ~H"""
    <code id={@id} class="font-mono whitespace-nowrap">{label(@source)}</code>
    """
  end

  defp source(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      class="font-mono whitespace-nowrap text-blue-600 hover:underline dark:text-blue-400"
      title={"Go to #{label(@source)}"}
      data-palette-label={"Go to #{label(@source)}"}
      {@attrs}
    >
      {label(@source)}
    </button>
    """
  end

  defp row_add_title(%{switch: nil}, type),
    do: "Add a choice to On error with a branch for #{type} alone"

  defp row_add_title(_summary, type), do: "Add a branch for #{type} to On error's choice"

  defp label(%{id: id}) when is_binary(id) and id != "", do: id
  defp label(%{path: path}), do: path

  defp detail(%{types: []}), do: "none named"

  defp detail(%{types: types, missing: missing}) do
    count = if length(types) == 1, do: "1 type", else: "#{length(types)} types"

    case missing do
      [] -> "#{count}, all handled"
      _some -> "#{count}, #{length(missing)} not handled"
    end
  end
end
