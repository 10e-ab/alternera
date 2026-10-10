defmodule ReactiveProxyWeb.Components.HostPatternField do
  @moduledoc """
  The host field of the pipeline editor and the tests editor: an explicit
  "Any host" choice or a host pattern, with what the pattern's
  `ReactiveProxy.HostPattern` tier means for the request path.

  The owner decides what "Any host" is stored as (`any_value`: `"*"` for a
  pipeline, `""` for a test, which saves as nil) and keeps the mode: the
  buttons send `set_host_mode` with `mode` `"any"` or `"pattern"` to
  `target`. Every DOM id starts with `id_prefix`: `<prefix>-field`,
  `<prefix>-any`, `<prefix>-specific`, `<prefix>-any-note`,
  `<prefix>-any-tag`, `<prefix>-suffix-note`, `<prefix>-pattern-note`,
  `<prefix>-pattern-tag`, `<prefix>-invalid`, `<prefix>-help`.
  """
  use Phoenix.Component

  alias ReactiveProxy.HostPattern

  @doc """
  A stored or typed host pattern that `HostPattern` reads as any host
  (`*`, `.*`, `^.*$`). An empty field is not a choice of any host: it is a
  host pattern still to be typed.
  """
  @spec any_host_pattern?(term()) :: boolean()
  def any_host_pattern?(value) when is_binary(value),
    do: String.trim(value) != "" and HostPattern.parse(value) == {:ok, :any}

  def any_host_pattern?(_value), do: false

  @doc "What a typed host pattern is: `:empty`, `:exact`, `{:suffix, suffix}`, `:pattern` or `:invalid`."
  @spec kind(term()) :: :empty | :exact | {:suffix, String.t()} | :pattern | :invalid
  def kind(value) when is_binary(value) do
    if String.trim(value) == "" do
      :empty
    else
      case HostPattern.parse(value) do
        {:ok, {:suffix, suffix, _port}} -> {:suffix, suffix}
        {:ok, {:pattern, _regex, _port}} -> :pattern
        {:ok, _exact} -> :exact
        {:error, _reason} -> :invalid
      end
    end
  end

  def kind(_value), do: :empty

  attr :id_prefix, :string, required: true
  attr :input_id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :any_host, :boolean, required: true
  attr :any_value, :string, required: true
  attr :target, :any, required: true
  attr :label, :string, default: "Host Pattern"
  attr :group_label, :string, required: true
  attr :required, :boolean, default: true

  attr :any_note, :string,
    default:
      "Checked on every request to this tenant, which can slow the proxy down. " <>
        "Use a specific host where you can."

  attr :class, :any, default: nil

  def field(assigns) do
    assigns = assign(assigns, :kind, if(assigns.any_host, do: :any, else: kind(assigns.value)))

    ~H"""
    <div id={"#{@id_prefix}-field"} class={@class}>
      <div class="flex items-center justify-between mb-1">
        <label
          for={if(!@any_host, do: @input_id)}
          class="block text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          {@label}
        </label>
        <div
          role="radiogroup"
          aria-label={@group_label}
          class="inline-flex rounded-md border border-gray-300 dark:border-gray-600 overflow-hidden text-xs"
        >
          <button
            type="button"
            id={"#{@id_prefix}-any"}
            role="radio"
            aria-checked={to_string(@any_host)}
            phx-click="set_host_mode"
            phx-value-mode="any"
            phx-target={@target}
            class={[
              "px-2 py-1",
              if(@any_host,
                do: "bg-blue-600 text-white",
                else: "bg-white text-gray-700 dark:bg-gray-700 dark:text-gray-200"
              )
            ]}
          >
            Any host
          </button>
          <button
            type="button"
            id={"#{@id_prefix}-specific"}
            role="radio"
            aria-checked={to_string(!@any_host)}
            phx-click="set_host_mode"
            phx-value-mode="pattern"
            phx-target={@target}
            class={[
              "px-2 py-1 border-l border-gray-300 dark:border-gray-600",
              if(@any_host,
                do: "bg-white text-gray-700 dark:bg-gray-700 dark:text-gray-200",
                else: "bg-blue-600 text-white"
              )
            ]}
          >
            Specific hosts
          </button>
        </div>
      </div>
      <%= if @any_host do %>
        <input type="hidden" name={@name} value={@any_value} />
        <p id={"#{@id_prefix}-any-note"} class="text-sm text-gray-600 dark:text-gray-400">
          <span
            id={"#{@id_prefix}-any-tag"}
            class="inline-flex items-center px-1.5 py-0.5 mr-1 rounded text-xs font-medium bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-200"
          >
            performance
          </span>
          {@any_note}
        </p>
      <% else %>
        <input
          type="text"
          id={@input_id}
          name={@name}
          value={@value}
          required={@required}
          aria-describedby={"#{@id_prefix}-help"}
          class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          placeholder="api.example.com, *.example.com or localhost:8082"
        />
        <%= case @kind do %>
          <% {:suffix, suffix} -> %>
            <p id={"#{@id_prefix}-suffix-note"} class="mt-1 text-xs text-gray-600 dark:text-gray-400">
              Matches every host below {suffix}, not {suffix} itself.
            </p>
          <% :pattern -> %>
            <p id={"#{@id_prefix}-pattern-note"} class="mt-1 text-xs text-gray-600 dark:text-gray-400">
              <span
                id={"#{@id_prefix}-pattern-tag"}
                class="inline-flex items-center px-1.5 py-0.5 mr-1 rounded text-xs font-medium bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-200"
              >
                pattern
              </span>
              Not indexed: checked on every request.
            </p>
          <% :invalid -> %>
            <p id={"#{@id_prefix}-invalid"} class="mt-1 text-xs text-red-600 dark:text-red-400">
              Not a host pattern.
            </p>
          <% _exact_or_empty -> %>
        <% end %>
        <p id={"#{@id_prefix}-help"} class="mt-1 text-xs text-gray-500 dark:text-gray-400">
          A host (api.example.com), *.example.com, a glob (api-*.example.com) or a
          regular expression starting with ^, optionally with :port.
          *.x matches every host below x, not x itself.
        </p>
      <% end %>
    </div>
    """
  end
end
