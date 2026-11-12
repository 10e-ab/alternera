defmodule AlterneraProxyWeb.PipelinesLive.Plugins.ConfigurationEditor.PluginSettingsGroup do
  @moduledoc """
  The Plugin settings group of the Configuration step's editor
  (`PipelinesLive.Plugins.ConfigurationEditor`): the step's `plugins` key,
  `%{plugin id => %{key => value}}`, which the runner fills into the steps
  of those plugins that leave the keys empty
  (`Plugins.Configuration.PluginSettings`).

  An Add plugin picker lists the installed plugins this installation may
  use that have configurable fields (`AlterneraProxy.Plugin.configurable_fields/1`),
  Configuration itself left out. Each chosen plugin shows the fields it
  holds, each drawn from its schema (an enum as a select, a boolean as
  On/Off, an integer as a number, a string as a line, a list of strings
  one per line, any other list or map as JSON), and an Add setting picker
  with the rest. A field marked `configurable: :only` is set nowhere else,
  and says so. A plugin and a field each have a remove button.

  A field added and not yet given a value is stored empty (`""`), which
  `PluginSettings` skips, so the row stays in the editor without setting
  anything. A value that is not of the field's type (a number that is not
  whole, JSON that does not parse) is kept as typed, and the save names it
  at this step.
  """
  use AlterneraProxyWeb, :html

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Plugin

  @doc "The installed plugins a Configuration step may set, by name: `[{id, name, module}]`."
  @spec offered() :: [{String.t(), String.t(), module()}]
  def offered do
    for module <- PluginRegistry.available(),
        meta = module.__plugin__(),
        meta.id != "configuration",
        Plugin.configurable_fields(module) != [] do
      {meta.id, meta.name, module}
    end
    |> Enum.sort_by(fn {_id, name, _module} -> String.downcase(name) end)
  end

  @doc "The step's `plugins` value as an object of objects; anything else reads as empty."
  @spec plugins(map() | nil) :: %{String.t() => map()}
  def plugins(settings) when is_map(settings) do
    case Map.get(settings, "plugins") do
      %{} = plugins -> Map.new(plugins, fn {id, values} -> {to_string(id), values} end)
      _other -> %{}
    end
  end

  def plugins(_settings), do: %{}

  @doc """
  The settings with `plugins` replaced; an empty one drops the key, so a
  step that sets no plugin stores none.
  """
  @spec put_plugins(map() | nil, map()) :: map()
  def put_plugins(settings, plugins) when plugins == %{},
    do: Map.delete(settings || %{}, "plugins")

  def put_plugins(settings, plugins), do: Map.put(settings || %{}, "plugins", plugins)

  @doc "A plugin's configurable field by key, or nil (an uninstalled plugin, a key it no longer has)."
  @spec field(String.t(), String.t()) :: map() | nil
  def field(id, key) do
    case PluginRegistry.fetch(id) do
      {:ok, module} -> Enum.find(Plugin.configurable_fields(module), &(&1.key == key))
      :error -> nil
    end
  end

  @doc """
  A value as typed into a field's input, as the step stores it: an integer
  read as one when it is whole, `"true"`/`"false"` as booleans, a list of
  strings one per line, another list or a map as JSON. What does not read
  is kept as typed; `""` stays `""` (added, not set).
  """
  @spec stored_value(map() | nil, String.t()) :: term()
  def stored_value(_field, ""), do: ""

  def stored_value(%{type: :integer}, raw) do
    case Integer.parse(String.trim(raw)) do
      {number, ""} -> number
      _other -> raw
    end
  end

  def stored_value(%{type: :boolean}, "true"), do: true
  def stored_value(%{type: :boolean}, "false"), do: false

  def stored_value(%{type: :list, item: :string}, raw) do
    raw |> String.split(~r/\R/) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  def stored_value(%{type: type}, raw) when type in [:list, :map] do
    case Jason.decode(raw) do
      {:ok, value} when type == :list and is_list(value) -> value
      {:ok, value} when type == :map and is_map(value) -> value
      _other -> raw
    end
  end

  def stored_value(_field, raw), do: raw

  @doc "A stored value as its field's input shows it."
  @spec shown_value(map() | nil, term()) :: String.t()
  def shown_value(_field, nil), do: ""
  def shown_value(_field, value) when is_binary(value), do: value
  def shown_value(_field, value) when is_boolean(value) or is_integer(value), do: to_string(value)

  def shown_value(%{type: :list, item: :string}, value) when is_list(value),
    do: value |> Enum.filter(&is_binary/1) |> Enum.join("\n")

  def shown_value(_field, value), do: Jason.encode!(value, pretty: true)

  @doc "The group: one card per chosen plugin, then the Add plugin picker."
  attr :prefix, :string, required: true
  attr :plugins, :map, required: true, doc: "the step's `plugins`"
  attr :read_only, :boolean, default: false
  attr :myself, :any, required: true

  def group(assigns) do
    offered = offered()
    names = Map.new(offered, fn {id, name, _module} -> {id, name} end)

    assigns =
      assign(assigns,
        names: names,
        chosen: assigns.plugins |> Map.keys() |> Enum.sort_by(&String.downcase(names[&1] || &1)),
        addable:
          Enum.reject(offered, fn {id, _name, _module} -> Map.has_key?(assigns.plugins, id) end)
      )

    ~H"""
    <div id={"#{@prefix}-plugin-settings"} class="space-y-3">
      <div>
        <h4 class="text-xs font-semibold text-gray-700 dark:text-gray-200">Plugin settings</h4>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Values for other plugins' steps in the requests this pipeline matches. A step that leaves such a setting empty runs with the value of the last Configuration step before it; a step's own value always wins. A value holds text and {"{{NAME}}"} or {"{{secret.NAME}}"} references.
        </p>
      </div>

      <div
        :for={id <- @chosen}
        id={"#{@prefix}-plugin-#{id}"}
        class="border border-gray-200 dark:border-gray-700 rounded-md p-3 space-y-3"
      >
        <.plugin_block
          prefix={@prefix}
          id={id}
          name={@names[id]}
          values={plugin_values(@plugins, id)}
          read_only={@read_only}
          myself={@myself}
        />
      </div>

      <div :if={not @read_only and @addable != []}>
        <label
          for={"#{@prefix}-plugin-add"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Add plugin
        </label>
        <select
          id={"#{@prefix}-plugin-add"}
          name="plugin"
          phx-change="add_plugin"
          phx-target={@myself}
          class="alternera-input-sm w-full"
        >
          <option value="">Choose a plugin…</option>
          <option :for={{id, name, _module} <- @addable} value={id}>{name}</option>
        </select>
      </div>
      <p
        :if={not @read_only and @addable == [] and @chosen == []}
        id={"#{@prefix}-plugin-none"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        No installed plugin has settings a Configuration step may set.
      </p>
    </div>
    """
  end

  defp plugin_values(plugins, id) do
    case Map.get(plugins, id) do
      %{} = values -> Map.new(values, fn {key, value} -> {to_string(key), value} end)
      _other -> %{}
    end
  end

  attr :prefix, :string, required: true
  attr :id, :string, required: true
  attr :name, :string, default: nil, doc: "nil when the plugin is not installed or not usable"
  attr :values, :map, required: true
  attr :read_only, :boolean, required: true
  attr :myself, :any, required: true

  defp plugin_block(assigns) do
    fields =
      case PluginRegistry.fetch(assigns.id) do
        {:ok, module} -> Plugin.configurable_fields(module)
        :error -> []
      end

    assigns =
      assign(assigns,
        shown: Enum.filter(fields, &Map.has_key?(assigns.values, &1.key)),
        addable: Enum.reject(fields, &Map.has_key?(assigns.values, &1.key)),
        unknown:
          assigns.values |> Map.keys() |> Kernel.--(Enum.map(fields, & &1.key)) |> Enum.sort()
      )

    ~H"""
    <div class="flex items-center justify-between gap-2">
      <span class="text-sm font-medium text-gray-800 dark:text-gray-100">
        {@name || @id} <span class="font-mono text-xs text-gray-500 dark:text-gray-300">{@id}</span>
      </span>
      <button
        :if={not @read_only}
        type="button"
        id={"#{@prefix}-plugin-#{@id}-remove"}
        phx-click="remove_plugin"
        phx-value-plugin={@id}
        phx-target={@myself}
        title={"Remove #{@name || @id}'s settings from this step"}
        aria-label={"Remove #{@name || @id}"}
        class="alternera-icon-btn"
      >
        <.icon name="hero-trash" class="w-4 h-4" />
      </button>
    </div>
    <p :if={is_nil(@name)} class="text-xs text-gray-500 dark:text-gray-300">
      No usable plugin {@id} is installed, so these values set nothing. Remove them to save the step.
    </p>

    <.plugin_field
      :for={field <- @shown}
      prefix={@prefix}
      plugin={@id}
      field={field}
      value={Map.get(@values, field.key)}
      read_only={@read_only}
      myself={@myself}
    />

    <div :for={key <- @unknown} class="flex items-center justify-between gap-2 text-xs">
      <span class="text-gray-600 dark:text-gray-300">
        <span class="font-mono">{key}</span>: not a setting a Configuration step may set
      </span>
      <button
        :if={not @read_only}
        type="button"
        phx-click="remove_plugin_field"
        phx-value-plugin={@id}
        phx-value-key={key}
        phx-target={@myself}
        aria-label={"Remove #{key}"}
        class="alternera-icon-btn"
      >
        <.icon name="hero-x-mark" class="w-4 h-4" />
      </button>
    </div>

    <div :if={not @read_only and @addable != []}>
      <select
        id={"#{@prefix}-plugin-#{@id}-add"}
        name={"add_field[#{@id}]"}
        phx-change="add_plugin_field"
        phx-target={@myself}
        aria-label={"Add a setting of #{@name || @id}"}
        class="alternera-input-xs"
      >
        <option value="">Add setting…</option>
        <option :for={field <- @addable} value={field.key}>{field.key}</option>
      </select>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :plugin, :string, required: true
  attr :field, :map, required: true
  attr :value, :any, required: true
  attr :read_only, :boolean, required: true
  attr :myself, :any, required: true

  defp plugin_field(assigns) do
    assigns =
      assign(assigns,
        dom: "#{assigns.prefix}-plugin-#{assigns.plugin}-#{assigns.field.key}",
        name: "plugin_values[#{assigns.plugin}][#{assigns.field.key}]",
        shown: shown_value(assigns.field, assigns.value)
      )

    ~H"""
    <div id={"#{@dom}-row"}>
      <div class="flex items-center justify-between gap-2">
        <label for={@dom} class="block text-xs font-medium text-gray-700 dark:text-gray-300">
          <span class="font-mono">{@field.key}</span>
          <.alternera_badge
            :if={Map.get(@field, :configurable) == :only}
            color="indigo"
            variant="small"
            class="ml-1"
            title="Set only by a Configuration step: the plugin's own steps do not hold it"
          >
            Configuration only
          </.alternera_badge>
        </label>
        <button
          :if={not @read_only}
          type="button"
          id={"#{@dom}-remove"}
          phx-click="remove_plugin_field"
          phx-value-plugin={@plugin}
          phx-value-key={@field.key}
          phx-target={@myself}
          aria-label={"Remove #{@field.key}"}
          title={"Remove #{@field.key}"}
          class="alternera-icon-btn"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <%= case input_kind(@field) do %>
        <% :enum -> %>
          <select
            id={@dom}
            name={@name}
            disabled={@read_only}
            phx-change="plugin_value"
            phx-target={@myself}
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full"
          >
            <option value="">Not set</option>
            <option :for={value <- @field.values} value={value} selected={@shown == value}>
              {value}
            </option>
          </select>
        <% :boolean -> %>
          <select
            id={@dom}
            name={@name}
            disabled={@read_only}
            phx-change="plugin_value"
            phx-target={@myself}
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full"
          >
            <option value="">Not set</option>
            <option value="true" selected={@shown == "true"}>On</option>
            <option value="false" selected={@shown == "false"}>Off</option>
          </select>
        <% :integer -> %>
          <input
            type="number"
            id={@dom}
            name={@name}
            value={@shown}
            min={range_bound(@field, 0)}
            max={range_bound(@field, 1)}
            disabled={@read_only}
            phx-change="plugin_value"
            phx-debounce="300"
            phx-target={@myself}
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full"
          />
        <% :lines -> %>
          <textarea
            id={@dom}
            name={@name}
            rows="3"
            disabled={@read_only}
            phx-change="plugin_value"
            phx-debounce="300"
            phx-target={@myself}
            placeholder="One per line"
            spellcheck="false"
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full font-mono"
          >{@shown}</textarea>
        <% :json -> %>
          <textarea
            id={@dom}
            name={@name}
            rows="4"
            disabled={@read_only}
            phx-change="plugin_value"
            phx-debounce="300"
            phx-target={@myself}
            placeholder={if @field.type == :map, do: "{ }", else: "[ ]"}
            spellcheck="false"
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full font-mono"
          >{@shown}</textarea>
        <% :string -> %>
          <input
            type="text"
            id={@dom}
            name={@name}
            value={@shown}
            disabled={@read_only}
            phx-change="plugin_value"
            phx-debounce="300"
            phx-target={@myself}
            spellcheck="false"
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full font-mono"
          />
      <% end %>
      <p id={"#{@dom}-help"} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {@field.description}
      </p>
    </div>
    """
  end

  defp input_kind(%{type: :enum}), do: :enum
  defp input_kind(%{type: :boolean}), do: :boolean
  defp input_kind(%{type: :integer}), do: :integer
  defp input_kind(%{type: :list, item: :string}), do: :lines
  defp input_kind(%{type: type}) when type in [:list, :map], do: :json
  defp input_kind(_field), do: :string

  defp range_bound(%{range: range}, index) when is_tuple(range), do: elem(range, index)
  defp range_bound(_field, _index), do: nil
end
