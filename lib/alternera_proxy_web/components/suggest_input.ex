defmodule AlterneraProxyWeb.Components.SuggestInput do
  @moduledoc """
  A text input that suggests values from a list in a dropdown right under
  its left edge: header and query parameter names, JSON paths, store names,
  `{{VARIABLE}}` references.

  The list is the `SuggestInput` hook's (`assets/js/hooks/suggest_input.js`):
  the hook sits on the input, reads `data-suggestions` (a JSON array of
  strings) on every update and builds the dropdown inside the sibling
  `#<id>-suggestions` container, which is rendered empty with
  `phx-update="ignore"` so LiveView leaves it to the hook. This component
  owns that contract: the `relative` wrapper, the container's id and
  placement, the JSON and `autocomplete="off"`.

  A native `<datalist>` is not used because the browser places its popup
  itself, off to the right on a wide input.

  Accepting a suggestion sets the value and dispatches `input` (so a
  `phx-change` sends it) and, on an input with `phx-keyup`, a `keyup` too.
  A `phx-blur` input reports when it loses focus, as with typed text.

  `mode` says what a pick completes: the whole value (`"value"`), the item
  of a comma-separated list the cursor is in (`"list"`), or a `{{NAME`
  reference before the cursor, written out as `{{NAME}}` (`"variable"`).

  Without suggestions (`nil` or `[]`) the input renders plain, with no
  hook. The wrapper is rendered either way, so layout classes belong on
  `wrapper_class`, and the input usually takes `w-full`.
  """
  use Phoenix.Component

  @doc """
  A text input with a suggestion dropdown.

  `suggestions` is a list of strings, or the list already JSON-encoded
  (for a caller that encodes once and shares it between many inputs). An
  entry may also be a map `%{value: ..., label: ..., description: ...}`:
  the label (default: the value) is shown, with the description on a line
  under it.
  The inner block renders inside the wrapper, after the input.

  ## Examples

      <.suggest_input
        id="header-name"
        name="header_name"
        value={@name}
        suggestions={@header_names}
        phx-change="change"
        class="w-full font-mono"
      />
  """
  attr :id, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "text"

  attr :suggestions, :any,
    default: nil,
    doc: "a list of strings or option maps, the same list as JSON, or nil/[] for none"

  attr :mode, :string, default: "value", values: ~w(value list variable)

  attr :class, :any, default: nil, doc: "the input's classes"
  attr :wrapper_class, :any, default: nil, doc: "classes beside `relative` on the wrapper"

  attr :rest, :global,
    include: ~w(name placeholder disabled readonly required form spellcheck maxlength autofocus)

  slot :inner_block

  def suggest_input(assigns) do
    assigns = assign(assigns, :json, encode(assigns.suggestions))

    ~H"""
    <div class={["relative", @wrapper_class]}>
      <input
        type={@type}
        id={@id}
        value={@value}
        phx-hook={@json && "SuggestInput"}
        data-suggestions={@json}
        data-suggest-mode={@json && @mode != "value" && @mode}
        autocomplete="off"
        class={@class}
        {@rest}
      />
      <div
        :if={@json}
        id={"#{@id}-suggestions"}
        phx-update="ignore"
        class="absolute left-0 top-full z-30 mt-1 min-w-full w-max max-w-[max(100%,24rem)]"
      >
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp encode(nil), do: nil
  defp encode([]), do: nil
  defp encode(list) when is_list(list), do: Jason.encode!(list)
  defp encode(json) when is_binary(json), do: json
end
