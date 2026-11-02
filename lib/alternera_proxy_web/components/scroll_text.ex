defmodule AlterneraProxyWeb.Components.ScrollText do
  @moduledoc """
  A block of text that scrolls in its own box: a body preview, a log, a
  stored file's first lines.

  A box that scrolls must be reachable from the keyboard, or someone without
  a mouse sees its first screenful and nothing else; once it is a tab stop it
  needs a role and a name, or it is announced as a blank stop. `scroll_pre/1`
  carries all three, so a caller sets only what the box shows and how it is
  laid out.
  """
  use Phoenix.Component

  @doc """
  A `<pre>` that scrolls, focusable and named.

  ## Examples

      <.scroll_pre
        id="test-response-body-preview"
        label="Response body preview"
        class="px-3 py-2 m-0 font-mono text-xs max-h-72 whitespace-pre-wrap break-all"
      >{@body}</.scroll_pre>
  """
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "the box's accessible name"
  attr :class, :any, default: nil, doc: "the look and the height cap; overflow-auto is added"
  attr :rest, :global
  slot :inner_block, required: true

  def scroll_pre(assigns) do
    ~H"""
    <pre
      id={@id}
      tabindex="0"
      role="region"
      aria-label={@label}
      class={["overflow-auto", @class]}
      {@rest}
    >{render_slot(@inner_block)}</pre>
    """
  end
end
