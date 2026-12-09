defmodule AlterneraWeb.PipelinesLive.Plugins.ConfigurationEditor.PluginSettingsGroup do
  @moduledoc """
  The Plugin settings group of the Configuration step's editor
  (`PipelinesLive.Plugins.ConfigurationEditor`): the step's `plugins` key,
  `%{plugin id => %{key => value}}`, which the runner fills into the steps
  of those plugins that leave the keys empty
  (`Plugins.Configuration.PluginSettings`).

  An Add plugin picker lists the installed step plugins this installation
  may use, Configuration, the pivots and the container plugins left out:
  one with configurable fields (`Alternera.Plugin.configurable_fields/1`)
  for those, any for its step defaults. Each chosen plugin shows the fields it
  holds, each drawn from its schema (an enum as a select, a boolean as
  On/Off, an integer as a number, a string as a line, a list of strings
  one per line, any other list or map as JSON), and an Add setting picker
  with the rest. A field marked `configurable: :only` is set nowhere else,
  and says so. A plugin and a field each have a remove button.

  Under the fields, **New steps in this pipeline** holds the plugin's step
  defaults (`step_defaults`: On error and a timeout,
  `Plugins.Configuration.StepDefaults`), which a step of the plugin added
  to this pipeline starts with; none changes a step that exists.

  A field added and not yet given a value is stored empty (`""`), which
  `PluginSettings` skips, so the row stays in the editor without setting
  anything. A value that is not of the field's type (a number that is not
  whole, JSON that does not parse) is kept as typed, and the save names it
  at this step.
  """
  use AlterneraWeb, :html

  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin
  alias Alternera.Plugins.Configuration.PluginSettings

  @defaults_key PluginSettings.step_defaults_key()

  @doc """
  The installed plugins a Configuration step may name, by name: `[{id,
  name, module}]`. Every step plugin may have step defaults, so every one
  is offered but Configuration itself, the pivots (Continue, Upstream) and
  the container plugins, which take no On error or timeout.
  """
  @spec offered() :: [{String.t(), String.t(), module()}]
  def offered do
    left_out = ["configuration", "continue", "upstream" | Node.around_plugins()]

    for module <- PluginRegistry.all(),
        meta = module.__plugin__(),
        meta.id not in left_out do
      {meta.id, meta.name, module}
    end
    |> Enum.sort_by(fn {_id, name, _module} -> String.downcase(name) end)
  end

  @doc "The reserved key of a plugin's entry that holds its step defaults."
  @spec defaults_key() :: String.t()
  def defaults_key, do: @defaults_key

  @doc """
  A step default as typed into its input, as the step stores it: On error
  as picked, a timeout read as a whole number when it is one (kept as
  typed otherwise, so the save names it); `""` leaves the key out.
  """
  @spec stored_default(String.t(), String.t()) :: term()
  def stored_default(_key, ""), do: nil

  def stored_default("timeout_ms", raw) do
    case Integer.parse(String.trim(raw)) do
      {number, ""} -> number
      _other -> raw
    end
  end

  def stored_default(_key, raw), do: raw

  @doc "A plugin's entry with its step defaults replaced; no default left drops the key."
  @spec put_default(map(), String.t(), term()) :: map()
  def put_default(values, key, value) do
    defaults =
      case Map.get(values, @defaults_key) do
        %{} = defaults -> defaults
        _other -> %{}
      end

    defaults =
      if value in [nil, ""], do: Map.delete(defaults, key), else: Map.put(defaults, key, value)

    if defaults == %{},
      do: Map.delete(values, @defaults_key),
      else: Map.put(values, @defaults_key, defaults)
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

  def stored_value(%{type: type}, raw) when type in [:list, :map, :json] do
    case Jason.decode(raw) do
      {:ok, value} when type == :list and is_list(value) -> value
      {:ok, value} when type == :map and is_map(value) -> value
      {:ok, value} when type == :json -> value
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

  attr :review, :map,
    default: %{},
    doc: "per plugin id, a changed default's review (`StepDefaultsReview`)"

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
          Values for other plugins' steps in the requests this pipeline matches. A step that leaves such a setting empty runs with the value of the last Configuration step before it; a step's own value always wins. A value holds text and {"{{NAME}}"} or {"{{secret.NAME}}"} references. Under New steps in this pipeline, a plugin's On error and timeout are what a step of it added to this pipeline starts with.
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
        <.defaults_block
          prefix={@prefix}
          id={id}
          name={@names[id]}
          defaults={plugin_defaults(@plugins, id)}
          read_only={@read_only}
          myself={@myself}
        />
        <.review_callout
          :for={item <- List.wrap(@review[id])}
          prefix={@prefix}
          id={id}
          name={@names[id] || id}
          item={item}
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
      %{} = values ->
        values
        |> Map.new(fn {key, value} -> {to_string(key), value} end)
        |> Map.delete(@defaults_key)

      _other ->
        %{}
    end
  end

  defp plugin_defaults(plugins, id) do
    with %{} = values <- Map.get(plugins, id),
         %{} = defaults <- Map.get(values, @defaults_key, Map.get(values, :step_defaults)) do
      Map.new(defaults, fn {key, value} -> {to_string(key), value} end)
    else
      _other -> %{}
    end
  end

  attr :prefix, :string, required: true
  attr :id, :string, required: true
  attr :name, :string, default: nil
  attr :defaults, :map, required: true
  attr :read_only, :boolean, required: true
  attr :myself, :any, required: true

  # The plugin's step defaults: what a step of it added to this pipeline
  # starts with.
  defp defaults_block(assigns) do
    assigns =
      assign(assigns,
        dom: "#{assigns.prefix}-plugin-#{assigns.id}-defaults",
        on_error: to_string(Map.get(assigns.defaults, "on_error") || ""),
        timeout: to_string(Map.get(assigns.defaults, "timeout_ms") || ""),
        max: Runner.max_timeout_ms()
      )

    ~H"""
    <div id={@dom} class="border-t border-gray-200 dark:border-gray-700 pt-2 space-y-2">
      <div>
        <h5 class="text-xs font-semibold text-gray-700 dark:text-gray-200">
          New steps in this pipeline
        </h5>
        <p id={"#{@dom}-help"} class="text-xs text-gray-500 dark:text-gray-300">
          A {@name || @id} step added to this pipeline starts with these; a step that exists keeps its own.
        </p>
      </div>
      <div class="grid grid-cols-2 gap-2">
        <div>
          <label
            for={"#{@dom}-on-error"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            On error
          </label>
          <select
            id={"#{@dom}-on-error"}
            name={"plugin_defaults[#{@id}][on_error]"}
            disabled={@read_only}
            phx-change="plugin_default"
            phx-target={@myself}
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full"
          >
            <option value="">The plugin's own</option>
            <option value="fail" selected={@on_error == "fail"}>Fail</option>
            <option value="continue" selected={@on_error == "continue"}>Continue</option>
          </select>
        </div>
        <div>
          <label
            for={"#{@dom}-timeout"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Timeout (ms)
          </label>
          <input
            type="number"
            id={"#{@dom}-timeout"}
            name={"plugin_defaults[#{@id}][timeout_ms]"}
            value={@timeout}
            min="1"
            max={@max}
            placeholder={"Default, up to #{@max}"}
            disabled={@read_only}
            phx-change="plugin_default"
            phx-debounce="300"
            phx-target={@myself}
            aria-describedby={"#{@dom}-help"}
            class="alternera-input-sm w-full"
          />
        </div>
      </div>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :item, :map, required: true
  attr :read_only, :boolean, required: true
  attr :myself, :any, required: true

  # A default changed against the saved pipeline while steps of the plugin
  # hold the previous one: the count and Apply to steps…
  defp review_callout(assigns) do
    ~H"""
    <.callout id={"#{@prefix}-plugin-#{@id}-review"} kind={:info} size={:sm}>
      <p>{@item.summary}</p>
      <div :if={not @read_only} class="mt-2">
        <button
          type="button"
          id={"#{@prefix}-plugin-#{@id}-review-open"}
          phx-click="step_defaults_review"
          phx-value-plugin={@id}
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Apply to steps…
        </button>
      </div>
    </.callout>
    """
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
          assigns.values
          |> Map.keys()
          |> Kernel.--([@defaults_key | Enum.map(fields, & &1.key)])
          |> Enum.sort()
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
        <option :for={field <- @addable} value={field.key}>{Plugin.field_label(field)}</option>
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
          <span class={if(Plugin.field_label(@field) == @field.key, do: "font-mono")}>
            {Plugin.field_label(@field)}
          </span>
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
      <.setting_input
        id={@dom}
        name={@name}
        field={@field}
        value={@shown}
        read_only={@read_only}
        phx-change="plugin_value"
        phx-target={@myself}
      />
      <.help_text id={"#{@dom}-help"} text={@field.description} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, default: nil, doc: "a schema entry's description"

  @doc """
  A setting's help text under its input, its `code` spans (between
  backticks, as plugin and source schemas write them) drawn as code
  rather than shown with their backticks. Shared with the schedule
  editor's source settings.
  """
  def help_text(assigns) do
    assigns = assign(assigns, :parts, code_parts(assigns.text || ""))

    ~H"""
    <p id={@id} class="text-xs text-gray-500 dark:text-gray-300 mt-1" phx-no-format>
      <%= for {kind, part} <- @parts do %><%= if kind == :code do %><code class="font-mono">{part}</code><% else %>{part}<% end %><% end %>
    </p>
    """
  end

  @doc """
  A text cut at its backticks: `{:code, text}` for what stood between a
  pair, `{:text, text}` for the rest. A backtick without its pair stays
  as it is.
  """
  @spec code_parts(String.t()) :: [{:text | :code, String.t()}]
  def code_parts(text) do
    pieces = String.split(text, "`")
    # An even count of pieces is an odd count of backticks: the last one
    # has no pair and goes back into the text after it.
    {pieces, tail} =
      if rem(length(pieces), 2) == 0,
        do: {Enum.drop(pieces, -1), "`" <> List.last(pieces)},
        else: {pieces, nil}

    parts =
      pieces
      |> Enum.with_index()
      |> Enum.map(fn {piece, i} -> {if(rem(i, 2) == 1, do: :code, else: :text), piece} end)

    (parts ++ if(tail, do: [{:text, tail}], else: []))
    |> Enum.reject(fn {_kind, piece} -> piece == "" end)
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :field, :map, required: true, doc: "a schema entry (`Plugin.Settings`)"
  attr :value, :string, required: true, doc: "the value as shown (`shown_value/2`)"
  attr :read_only, :boolean, default: false
  attr :class, :string, default: "alternera-input-sm w-full"
  attr :rest, :global, include: ~w(phx-change phx-target)

  @doc """
  The input of one plugin setting, by its schema entry's type: a select for
  an enum and a boolean (On/Off), a number for an integer within its range,
  a textarea for a list of strings (one per line) and for a list or map
  (JSON), else a text line. Its help text is expected under it, as
  `"\#{id}-help"`. Shared by the Configuration step's Plugin settings and
  the schedule editor's source settings, so that a value round-trips
  through `stored_value/2` and `shown_value/2` in both.
  """
  def setting_input(assigns) do
    ~H"""
    <%= case input_kind(@field) do %>
      <% :enum -> %>
        <select
          id={@id}
          name={@name}
          disabled={@read_only}
          aria-describedby={"#{@id}-help"}
          class={@class}
          {@rest}
        >
          <option value="">Not set</option>
          <option :for={value <- @field.values} value={value} selected={@value == value}>
            {value}
          </option>
        </select>
      <% :boolean -> %>
        <select
          id={@id}
          name={@name}
          disabled={@read_only}
          aria-describedby={"#{@id}-help"}
          class={@class}
          {@rest}
        >
          <option value="">Not set</option>
          <option value="true" selected={@value == "true"}>On</option>
          <option value="false" selected={@value == "false"}>Off</option>
        </select>
      <% :integer -> %>
        <input
          type="number"
          id={@id}
          name={@name}
          value={@value}
          min={range_bound(@field, 0)}
          max={range_bound(@field, 1)}
          disabled={@read_only}
          phx-debounce="300"
          aria-describedby={"#{@id}-help"}
          class={@class}
          {@rest}
        />
      <% :lines -> %>
        <textarea
          id={@id}
          name={@name}
          rows="3"
          disabled={@read_only}
          phx-debounce="300"
          placeholder="One per line"
          spellcheck="false"
          aria-describedby={"#{@id}-help"}
          class={[@class, "font-mono"]}
          {@rest}
        >{@value}</textarea>
      <% :json -> %>
        <textarea
          id={@id}
          name={@name}
          rows="4"
          disabled={@read_only}
          phx-debounce="300"
          placeholder={if @field.type == :list, do: "[ ]", else: "{ }"}
          spellcheck="false"
          aria-describedby={"#{@id}-help"}
          class={[@class, "font-mono"]}
          {@rest}
        >{@value}</textarea>
      <% :string -> %>
        <input
          type="text"
          id={@id}
          name={@name}
          value={@value}
          disabled={@read_only}
          phx-debounce="300"
          autocomplete="off"
          spellcheck="false"
          aria-describedby={"#{@id}-help"}
          class={[@class, "font-mono"]}
          {@rest}
        />
    <% end %>
    """
  end

  defp input_kind(%{type: :enum}), do: :enum
  defp input_kind(%{type: :boolean}), do: :boolean
  defp input_kind(%{type: :integer}), do: :integer
  defp input_kind(%{type: :list, item: :string}), do: :lines
  defp input_kind(%{type: type}) when type in [:list, :map, :json], do: :json
  defp input_kind(_field), do: :string

  defp range_bound(%{range: range}, index) when is_tuple(range), do: elem(range, index)
  defp range_bound(_field, _index), do: nil
end
