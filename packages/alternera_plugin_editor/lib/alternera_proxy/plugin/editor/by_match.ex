defmodule AlterneraProxy.Plugin.Editor.ByMatch do
  @moduledoc """
  How a step editor shows a setting a Configuration step may fill
  (`AlterneraProxy.Plugin.configurable?/2`, "Settings by match" in the
  plugin contract): a step that leaves it empty runs with the value of the
  last Configuration step before it, so the empty field says so.

    * A text or number input takes `placeholder/3`: "From Configuration"
      with the value the step runs with in brackets ("From Configuration
      (60)"), and an example where it has neither.
    * A select or a segmented control gets a first choice
      (`choice_label/5`, "From Configuration (GET)") that stores the key
      left out; picking the default itself stores it, and the step's own
      value then wins over any Configuration step.
    * Both name the effective value: the values the Configuration steps
      that may run before the step set (the editor's `configured` prop,
      passed as the `configured:` option), and the plugin's default when
      none of them is certain to ("From Configuration (5000 or 30000, else
      60000)"). Which one applies depends on the request, so `title/3`
      says where each comes from, for the field's hover, while the step
      leaves the field empty.
    * An editor builds one `context/3` per render (its plugin, its
      `configured` prop and its stored settings) and passes it in place of
      the plugin: an input then takes `field/3`, its placeholder and hover
      as attributes to spread (`<input {ByMatch.field(@by_match, "ttl",
      default: "60")} />`), a select its first choice from
      `choice_label/5` and its hover from `title/3`.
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
  @longest 40

  @typedoc """
  A Configuration step that may set a key before the step: the `value` it
  sets, `from` where it is (pipeline, host, conditions, step), and
  `certain?` whether it runs on every request the step runs on.
  """
  @type source :: %{value: term(), from: String.t(), certain?: boolean()}

  @typedoc "The editor's `configured` prop: by key, the steps that may set it."
  @type configured :: %{optional(String.t()) => [source()]}

  @typedoc """
  What every field of one editor shares (`context/3`): the plugin, the
  editor's `configured` prop and the step's stored settings.
  """
  @type t :: %__MODULE__{plugin: module(), configured: configured(), settings: map()}

  defstruct [:plugin, configured: %{}, settings: %{}]

  @doc """
  The `t:t/0` an editor passes to this module's functions in place of the
  plugin: `configured` the editor's prop (nil reads as none), `settings`
  the step's stored settings, so a field the step sets itself shows no
  hover.
  """
  @spec context(module(), configured() | nil, map() | nil) :: t()
  def context(plugin, configured, settings),
    do: %__MODULE__{plugin: plugin, configured: configured || %{}, settings: settings || %{}}

  @doc """
  The placeholder and hover of `key`'s input as attributes to spread on
  it: `placeholder/3` and `title/3` with the same options.
  """
  @spec field(t(), String.t(), keyword()) :: %{
          placeholder: String.t() | nil,
          title: String.t() | nil
        }
  def field(%__MODULE__{} = context, key, opts \\ []),
    do: %{placeholder: placeholder(context, key, opts), title: title(context, key, opts)}

  @doc "Whether a Configuration step may set `key` of `plugin`'s settings."
  @spec configurable?(module(), String.t()) :: boolean()
  def configurable?(plugin, key), do: Plugin.configurable?(plugin, key)

  @doc """
  The placeholder of `key`'s input. Options: `default:` the value the
  plugin uses when nothing sets it ("From Configuration (60)"),
  `example:` a value to show the shape of, when nothing sets it and there
  is no default ("From Configuration, e.g. orders-service"), `fallback:`
  the placeholder when the field is not configurable (the default or the
  example otherwise), `configured:` the editor's `configured` prop and
  `labels:` the words for stored values (`value_text/2`).
  """
  @spec placeholder(module() | t(), String.t(), keyword()) :: String.t() | nil
  def placeholder(plugin, key, opts \\ [])

  def placeholder(%__MODULE__{} = context, key, opts),
    do: placeholder(context.plugin, key, with_configured(opts, context))

  def placeholder(plugin, key, opts) do
    default = Keyword.get(opts, :default)
    example = Keyword.get(opts, :example)

    cond do
      not configurable?(plugin, key) -> Keyword.get(opts, :fallback, default || example)
      sources(opts, key) != [] or default -> "#{@from} (#{effective(key, default, opts)})"
      example -> "#{@from}, e.g. #{example}"
      true -> @from
    end
  end

  @doc """
  The label of the choice that leaves `key` out: "From Configuration
  (GET)" with the plugin's default, "From Configuration" without one and
  nothing that sets it, and `fallback` (the editor's own empty choice, or
  nil for none) when the field is not configurable. Options as
  `placeholder/3`'s `configured:` and `labels:`.
  """
  @spec choice_label(module() | t(), String.t(), String.t() | nil, String.t() | nil, keyword()) ::
          String.t() | nil
  def choice_label(plugin, key, default, fallback \\ nil, opts \\ [])

  def choice_label(%__MODULE__{} = context, key, default, fallback, opts),
    do: choice_label(context.plugin, key, default, fallback, with_configured(opts, context))

  def choice_label(plugin, key, default, fallback, opts) do
    cond do
      not configurable?(plugin, key) -> fallback
      sources(opts, key) != [] or default -> "#{@from} (#{effective(key, default, opts)})"
      true -> @from
    end
  end

  @doc """
  The hover of `key`'s field while it is left to a Configuration step:
  each value a Configuration step that may run before the step sets, with
  where it is, and the default when none is certain to. Nil when the field
  is not configurable, and, given a `t:t/0`, when the step sets `key`
  itself: its own value wins, whatever a Configuration step sets. Options
  as `placeholder/3`'s `default:`, `configured:` and `labels:`.
  """
  @spec title(module() | t(), String.t(), keyword()) :: String.t() | nil
  def title(plugin, key, opts \\ [])

  def title(%__MODULE__{} = context, key, opts) do
    unless own?(context, key), do: title(context.plugin, key, with_configured(opts, context))
  end

  def title(plugin, key, opts) do
    if configurable?(plugin, key), do: hover(key, Keyword.get(opts, :default), opts)
  end

  defp own?(context, key), do: not Plugin.empty_setting?(Map.get(context.settings, key))

  defp with_configured(opts, context), do: Keyword.put(opts, :configured, context.configured)

  @doc """
  A stored value as a field shows it: `labels` first (a map from the
  stored value as text to its words, such as a select's choices), on and
  off for a boolean, a list joined with commas, cut at #{@longest} characters.
  """
  @spec value_text(term(), map()) :: String.t()
  def value_text(value, labels \\ %{}) do
    text =
      case Map.fetch(labels, to_text(value)) do
        {:ok, label} -> label
        :error -> words(value)
      end

    if String.length(text) > @longest,
      do: String.slice(text, 0, @longest - 1) <> "…",
      else: text
  end

  defp words(true), do: "on"
  defp words(false), do: "off"
  defp words(list) when is_list(list), do: Enum.map_join(list, ", ", &words/1)
  defp words(map) when is_map(map), do: Jason.encode!(map)
  defp words(value), do: to_text(value)

  defp to_text(value) when is_binary(value), do: value
  defp to_text(value) when is_map(value) or is_list(value), do: Jason.encode!(value)
  defp to_text(value), do: to_string(value)

  defp sources(opts, key) do
    case Keyword.get(opts, :configured) do
      %{} = configured -> configured |> Map.get(key, []) |> List.wrap()
      _none -> []
    end
  end

  # The values in brackets: those the Configuration steps set, joined with
  # "or", then the default ("not set" without one) unless one of them is
  # certain to run.
  defp effective(key, default, opts) do
    labels = Keyword.get(opts, :labels, %{})

    case sources(opts, key) do
      [] ->
        default

      sources ->
        values = sources |> Enum.map(&value_text(&1.value, labels)) |> Enum.uniq() |> or_list()

        if Enum.any?(sources, & &1.certain?),
          do: values,
          else: "#{values}, else #{default || "not set"}"
    end
  end

  defp or_list([one]), do: one
  defp or_list(values), do: Enum.join(Enum.drop(values, -1), ", ") <> " or " <> List.last(values)

  defp hover(key, default, opts) do
    labels = Keyword.get(opts, :labels, %{})

    case sources(opts, key) do
      [] ->
        if default,
          do: "No Configuration step sets it, so the default applies: #{default}.",
          else: "No Configuration step sets it."

      sources ->
        lines = Enum.map(sources, &"#{value_text(&1.value, labels)}: #{&1.from}")

        rest =
          cond do
            Enum.any?(sources, & &1.certain?) -> []
            default -> ["Otherwise the default: #{default}."]
            true -> ["Otherwise not set."]
          end

        Enum.join(
          ["Set by Configuration steps, for the requests they match:" | lines] ++ rest,
          "\n"
        )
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
