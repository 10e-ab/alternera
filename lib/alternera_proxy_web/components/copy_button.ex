defmodule AlterneraProxyWeb.Components.CopyButton do
  @moduledoc """
  The one copy-to-clipboard button, and the code block that carries it.

  Both run on the `CopyContent` hook in `assets/js/app.js`, which copies
  from exactly one source: a string (`text`), an element's text or a form
  field's current value (`selector`), the `<pre>` inside a container
  (`container_id`), or the rendered rows of the enclosing key/value list
  (`copy_kv`). It swaps the button's content for a check mark for two
  seconds once the text is on the clipboard.
  """
  use Phoenix.Component
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  @doc """
  An icon button (`alternera-icon-btn`) that copies to the clipboard.

  ## Examples

      <.copy_button id={"copy-id-\#{@exchange.id}"} text={@exchange.id} title="Copy Exchange ID" />

      <.copy_button id="copy-script" selector="#script-source" title="Copy the script" />
  """
  attr :id, :string, required: true
  attr :text, :string, default: nil, doc: "the string to copy"

  attr :selector, :string,
    default: nil,
    doc: "a CSS selector; copies that element's text, or a form field's current value"

  attr :container_id, :string, default: nil, doc: "copies the text of the `<pre>` inside it"

  attr :copy_kv, :boolean,
    default: false,
    doc:
      "Rebuild the text from the enclosing [data-kv-list]'s rendered rows instead " <>
        "of carrying a copy of them in an attribute."

  attr :title, :string, default: "Copy to clipboard"
  attr :size, :atom, values: [:sm, :md], default: :md, doc: "`:sm` is a 12px icon for dense rows"
  attr :class, :string, default: nil, doc: "layout only (position, margins)"
  attr :rest, :global

  def copy_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-hook="CopyContent"
      id={@id}
      data-copy-text={@text}
      data-copy-selector={@selector}
      data-container-id={@container_id}
      data-copy-kv={@copy_kv || nil}
      data-no-expand="true"
      class={["alternera-icon-btn", @class]}
      title={@title}
      aria-label={@title}
      {@rest}
    >
      <.icon
        name="hero-clipboard-document"
        class={if @size == :sm, do: "w-3 h-3", else: "w-4 h-4"}
      />
    </button>
    """
  end

  @doc """
  A block of code or shell commands with a copy button in its top-right
  corner. The button copies the block's text exactly as shown, so the
  clipboard and the page cannot drift apart.

  `id` is the button's; the `<pre>` is `"\#{id}-code"`. Mark the call
  `phx-no-format`, or the formatter re-indents the code inside it.

  ## Examples

      <.code_block id="copy-install-ubuntu" phx-no-format>sudo cp ~/Downloads/{@ca_filename} \\
        /usr/local/share/ca-certificates/AlterneraProxy-CA.crt
      sudo update-ca-certificates</.code_block>
  """
  attr :id, :string, required: true
  attr :title, :string, default: "Copy command"
  attr :label, :string, default: "Code", doc: "the block's accessible name"
  attr :rest, :global
  slot :inner_block, required: true

  def code_block(assigns) do
    ~H"""
    <div class="relative" {@rest}>
      <%!-- It scrolls sideways, so it is a named tab stop: see ScrollText. --%>
      <pre
        id={"#{@id}-code"}
        tabindex="0"
        role="region"
        aria-label={@label}
        class="p-3 pr-10 bg-gray-50 dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg text-xs text-gray-800 dark:text-gray-200 font-mono overflow-x-auto leading-relaxed"
      >{render_slot(@inner_block)}</pre>
      <.copy_button
        id={@id}
        selector={"##{@id}-code"}
        title={@title}
        class="absolute top-2 right-2"
      />
    </div>
    """
  end
end
