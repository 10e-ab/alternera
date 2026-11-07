defmodule AlterneraProxy.Plugin.Editor.Conditions do
  @moduledoc """
  A list of conditions in a step editor: the picker that adds one
  (`picker/1`), the rows that edit them (`rows/1`), the types a side offers
  (`types/1`) and a new condition of a type (`default_condition/1`).

  Conditions are the proxy's: their types, operators and fields are what its
  matcher evaluates, and the rows draw masked values, the steps before this
  one and the proxy user select. So the editor package draws them through
  the host's condition editor, named by `config :alternera_plugin_editor,
  :conditions, Module` (the proxy names
  `AlterneraProxyWeb.Components.ConditionEditor`), whose `picker/1`,
  `rows/1`, `node_types/1` and `default_condition/1` these call. Without a
  host, as in a plugin's own tests, the picker and the rows draw a note that
  conditions are edited in the pipeline editor, `types/1` answers `[]` and
  `default_condition/1` a bare `%{"type" => type, "value" => ""}`.

  The rows hold the conditions as a map of key to condition, and every
  event names a condition by its key alone; the step editor keeps them in
  its settings as lists and makes the keys itself (`"<list>-<index>"`, say).
  The events, all sent to `target`:

    * `add_node_condition`, from the picker, with
      `node_condition_type[<owner>]` the type picked;
    * `update_condition` (`key`, `field`, `value`);
    * `update_condition_operator` (a param named `operator_<key>`);
    * `update_condition_field` (`condition[<key>][<field>]`, `_target`
      naming it: the fields of a variable, step, response status,
      response header or error condition);
    * `remove_condition` (`key`).
  """

  use Phoenix.Component

  alias Phoenix.LiveView.TagEngine

  @doc """
  The select that adds a condition: `owner` names the list it adds to, which
  comes back in the event's `node_condition_type[<owner>]`.
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :owner, :string, required: true
  attr :types, :list, required: true, doc: "`{label, type}`, as `types/1` gives them"
  attr :target, :any, required: true
  attr :aria_label, :string, default: "Add condition"

  def picker(assigns) do
    host_component(:picker, assigns, [
      :id,
      :owner,
      :types,
      :target,
      :aria_label
    ])
  end

  @doc """
  The condition rows, each with its type, its fields and a remove button.
  `id_prefix` starts each row's DOM id, followed by its key; `text_event` is
  `"keyup"` (debounced, and on blur) or `"blur"`; `steps_before` are the
  earlier steps a step condition may read (the step editor's own
  `steps_before`); `numbered_labels` names each row's controls for a screen
  reader by position and type.
  """
  @doc type: :component
  attr :conditions, :map, required: true
  attr :target, :any, required: true
  attr :id_prefix, :string, required: true
  attr :text_event, :string, default: "keyup", values: ~w(blur keyup)
  attr :steps_before, :list, default: []
  attr :numbered_labels, :boolean, default: false
  attr :class, :string, default: "space-y-2"

  def rows(assigns) do
    host_component(:rows, assigns, [
      :conditions,
      :target,
      :id_prefix,
      :text_event,
      :steps_before,
      :numbered_labels,
      :class
    ])
  end

  @doc """
  The condition types a list read on `side` offers, `{label, type}`:
  `"request"` for one decided on the request, `"response"` for one decided on
  the response head, which adds the response's status and headers.
  """
  @spec types(String.t()) :: [{String.t(), String.t()}]
  def types(side) when is_binary(side) do
    case host() do
      nil -> []
      module -> module.node_types(side)
    end
  end

  @doc "A new condition of `type`, as the picker adds it."
  @spec default_condition(String.t()) :: map()
  def default_condition(type) when is_binary(type) do
    case host() do
      nil -> %{"type" => type, "value" => ""}
      module -> module.default_condition(type)
    end
  end

  defp host, do: Application.get_env(:alternera_plugin_editor, :conditions)

  defp host_component(name, assigns, keys) do
    case host() do
      nil ->
        ~H"""
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Conditions are edited in the pipeline editor.
        </p>
        """

      module ->
        TagEngine.component(
          Function.capture(module, name, 1),
          Enum.map(keys, &{&1, Map.fetch!(assigns, &1)}),
          {__MODULE__, __ENV__.function, __ENV__.file, __ENV__.line}
        )
    end
  end
end
