defmodule AlterneraProxyWeb.Components.HostPatternField do
  @moduledoc """
  The host field of the pipeline editor and the tests editor: an explicit
  "Any host" choice or a host pattern, with what the pattern's
  `AlterneraProxy.HostPattern` tier means for the request path.

  The owner decides what "Any host" is stored as (`any_value`: `"*"` for a
  pipeline, `""` for a test, which saves as nil) and keeps the mode: the
  buttons send `set_host_mode` with `mode` `"any"` or `"pattern"` to
  `target`. An owner that passes `private_value` (a pipeline:
  `[private]`, `AlterneraProxy.Pipelines.Private`) gets a third choice,
  "Private", sending `mode` `"private"`; `private` says it is the one
  chosen. Every DOM id starts with `id_prefix`: `<prefix>-field`,
  `<prefix>-any`, `<prefix>-specific`, `<prefix>-private`,
  `<prefix>-any-note`, `<prefix>-any-tag`, `<prefix>-private-note`,
  `<prefix>-suffix-note`, `<prefix>-invalid`, `<prefix>-help`.
  """
  use Phoenix.Component

  alias AlterneraProxy.HostPattern

  @doc """
  A stored or typed host pattern that `HostPattern` reads as any host
  (`*`, `.*`, `^.*$`). An empty field is not a choice of any host: it is a
  host pattern still to be typed.
  """
  @spec any_host_pattern?(term()) :: boolean()
  def any_host_pattern?(value) when is_binary(value),
    do: String.trim(value) != "" and HostPattern.parse(value) == {:ok, :any}

  def any_host_pattern?(_value), do: false

  @doc """
  What a typed host pattern is: `:empty`, `:exact`, `{:suffix, suffix}`,
  or `{:invalid, message}` for one `HostPattern.validate_match_host/1`
  refuses (a glob, a regular expression, a `:port`, bad syntax).
  """
  @spec kind(term()) :: :empty | :exact | {:suffix, String.t()} | {:invalid, String.t()}
  def kind(value) when is_binary(value) do
    with false <- String.trim(value) == "",
         :ok <- HostPattern.validate_match_host(value) do
      case HostPattern.parse(value) do
        {:ok, {:suffix, suffix, nil}} -> {:suffix, suffix}
        {:ok, _exact_or_any} -> :exact
      end
    else
      true -> :empty
      {:error, reason} -> {:invalid, HostPattern.match_host_message(value, reason)}
    end
  end

  def kind(_value), do: :empty

  @doc """
  The refusal the field shows under a typed value, or nil. An editor that
  lists its own errors for the field leaves this one out, so it is not
  shown twice.
  """
  @spec invalid_message(term()) :: String.t() | nil
  def invalid_message(value) do
    case kind(value) do
      {:invalid, message} -> message
      _valid_or_empty -> nil
    end
  end

  attr :id_prefix, :string, required: true
  attr :input_id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :any_host, :boolean, required: true
  attr :any_value, :string, required: true
  attr :private, :boolean, default: false
  attr :private_value, :string, default: nil, doc: "offer a Private choice storing this"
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
    kind =
      cond do
        assigns.private -> :private
        assigns.any_host -> :any
        true -> kind(assigns.value)
      end

    assigns = assign(assigns, kind: kind, pattern?: kind not in [:any, :private])

    ~H"""
    <div id={"#{@id_prefix}-field"} class={@class}>
      <div class="flex items-center justify-between mb-1">
        <label
          for={if(@pattern?, do: @input_id)}
          class="block text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          {@label}
        </label>
        <div
          role="radiogroup"
          aria-label={@group_label}
          class="ap-segmented"
        >
          <button
            type="button"
            id={"#{@id_prefix}-any"}
            role="radio"
            aria-checked={to_string(@kind == :any)}
            phx-click="set_host_mode"
            phx-value-mode="any"
            phx-target={@target}
            class="ap-segment"
          >
            Any host
          </button>
          <button
            type="button"
            id={"#{@id_prefix}-specific"}
            role="radio"
            aria-checked={to_string(@pattern?)}
            phx-click="set_host_mode"
            phx-value-mode="pattern"
            phx-target={@target}
            class="ap-segment"
          >
            Specific hosts
          </button>
          <button
            :if={@private_value}
            type="button"
            id={"#{@id_prefix}-private"}
            role="radio"
            aria-checked={to_string(@kind == :private)}
            phx-click="set_host_mode"
            phx-value-mode="private"
            phx-target={@target}
            class="ap-segment"
          >
            Private
          </button>
        </div>
      </div>
      <%= cond do %>
        <% @kind == :private -> %>
          <input type="hidden" name={@name} value={@private_value} />
          <p id={"#{@id_prefix}-private-note"} class="text-sm text-gray-600 dark:text-gray-400">
            Matches no request: it runs only when another pipeline's Call step
            calls it. Its match conditions are not used.
          </p>
        <% @kind == :any -> %>
          <input type="hidden" name={@name} value={@any_value} />
          <p id={"#{@id_prefix}-any-note"} class="text-sm text-gray-600 dark:text-gray-400">
            <span
              id={"#{@id_prefix}-any-tag"}
              class="ap-pill ap-pill-amber mr-1"
            >
              performance
            </span>
            {@any_note}
          </p>
        <% true -> %>
          <input
            type="text"
            id={@input_id}
            name={@name}
            value={@value}
            required={@required}
            aria-describedby={"#{@id_prefix}-help"}
            class="ap-input w-full"
            placeholder="api.example.com or *.example.com"
          />
          <%= case @kind do %>
            <% {:suffix, suffix} -> %>
              <p
                id={"#{@id_prefix}-suffix-note"}
                class="mt-1 text-xs text-gray-600 dark:text-gray-400"
              >
                Matches every host below {suffix}, not {suffix} itself.
              </p>
            <% {:invalid, message} -> %>
              <p id={"#{@id_prefix}-invalid"} class="mt-1 text-xs text-red-600 dark:text-red-400">
                {message}
              </p>
            <% _exact_or_empty -> %>
          <% end %>
          <p id={"#{@id_prefix}-help"} class="mt-1 text-xs text-gray-500 dark:text-gray-400">
            A host (api.example.com) or *.example.com, which matches every host
            below example.com, not example.com itself. Match a port with a Port
            condition.
          </p>
      <% end %>
    </div>
    """
  end
end
