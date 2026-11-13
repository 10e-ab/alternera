defmodule AlterneraProxy.Plugin.Editor.ByMatch do
  @moduledoc """
  How a step editor shows a setting a Configuration step may fill
  (`AlterneraProxy.Plugin.configurable?/2`, "Settings by match" in the
  plugin contract): a step that leaves it empty runs with the value of the
  last Configuration step before it, so the empty field says so.

    * A text or number input takes `placeholder/3`: "From Configuration",
      with the plugin's default after it where it has one ("From
      Configuration, else 60") and an example where the editor gave one.
    * A select or a segmented control gets a first choice
      (`choice_label/3`, "From Configuration (GET)") that stores the key
      left out; picking the default itself stores it, and the step's own
      value then wins over any Configuration step.
    * A required field that is configurable may be left empty: `note/1`
      says a Configuration step must set it, or the step fails
      `not_configured` when it runs.
    * A list with no entries says a Configuration step may set it
      (`empty_hint/1`); it is set whole, never merged.

  A field that is not configurable keeps the editor's own placeholder and
  choices: every function here falls back to them.
  """
  use Phoenix.Component

  alias AlterneraProxy.Plugin

  @from "From Configuration"

  @doc "Whether a Configuration step may set `key` of `plugin`'s settings."
  @spec configurable?(module(), String.t()) :: boolean()
  def configurable?(plugin, key), do: Plugin.configurable?(plugin, key)

  @doc """
  The placeholder of `key`'s input. Options: `default:` the value the
  plugin uses when nothing sets it ("From Configuration, else 60"),
  `example:` a value to show the shape of ("From Configuration, e.g.
  orders-service"), `fallback:` the placeholder when the field is not
  configurable (the default or the example otherwise).
  """
  @spec placeholder(module(), String.t(), keyword()) :: String.t() | nil
  def placeholder(plugin, key, opts \\ []) do
    default = Keyword.get(opts, :default)
    example = Keyword.get(opts, :example)

    cond do
      not configurable?(plugin, key) -> Keyword.get(opts, :fallback, default || example)
      default -> "#{@from}, else #{default}"
      example -> "#{@from}, e.g. #{example}"
      true -> @from
    end
  end

  @doc """
  The label of the choice that leaves `key` out: "From Configuration
  (GET)" with the plugin's default, "From Configuration" without one, and
  `fallback` (the editor's own empty choice, or nil for none) when the
  field is not configurable.
  """
  @spec choice_label(module(), String.t(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def choice_label(plugin, key, default, fallback \\ nil) do
    cond do
      not configurable?(plugin, key) -> fallback
      default -> "#{@from} (#{default})"
      true -> @from
    end
  end

  @doc """
  Under a required, configurable field left empty: a Configuration step for
  these requests must set it, or the step fails `not_configured`. Nothing
  for a field that holds a value, is not required or is not configurable.
  """
  attr :id, :string, required: true
  attr :plugin, :atom, required: true
  attr :key, :string, required: true
  attr :value, :any, required: true, doc: "the step's stored value"
  attr :class, :any, default: "mt-1 text-xs text-gray-500 dark:text-gray-300"

  def note(assigns) do
    assigns =
      assign(assigns, :show?, required_by_match?(assigns.plugin, assigns.key, assigns.value))

    ~H"""
    <p :if={@show?} id={@id} data-by-match-note class={@class}>
      Left empty, a Configuration step must set it for these requests; the step fails with not_configured otherwise.
    </p>
    """
  end

  @doc """
  Under a list or map a configurable field holds none of: a Configuration
  step may set it whole. Nothing when it holds entries or is not
  configurable.
  """
  attr :id, :string, required: true
  attr :plugin, :atom, required: true
  attr :key, :string, required: true
  attr :value, :any, required: true, doc: "the step's stored value"
  attr :class, :any, default: "mt-1 text-xs text-gray-500 dark:text-gray-300"

  def empty_hint(assigns) do
    assigns =
      assign(assigns,
        show?: Plugin.empty_setting?(assigns.value) and configurable?(assigns.plugin, assigns.key)
      )

    ~H"""
    <p :if={@show?} id={@id} data-by-match-note class={@class}>
      None here: a Configuration step for these requests may set them.
    </p>
    """
  end

  @doc "Whether `key` is required, configurable and empty in `value` (`note/1` shows)."
  @spec required_by_match?(module(), String.t(), term()) :: boolean()
  def required_by_match?(plugin, key, value) do
    Plugin.empty_setting?(value) and configurable?(plugin, key) and
      Enum.any?(plugin.settings_schema(), &(&1.key == key and &1.required))
  end
end
