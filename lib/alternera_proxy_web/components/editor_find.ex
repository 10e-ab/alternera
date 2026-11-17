defmodule AlterneraProxyWeb.Components.EditorFind do
  @moduledoc """
  A find box for a code editor (the `LuaEditor` hook on a textarea with
  `data-find="true"`): every match in the editor's text is marked, Enter
  and Shift+Enter step through them, Escape or the × clears the box, and
  Ctrl/Cmd+F in the editor comes here with the selected text. See the
  `EditorFind` hook. Client-side only; nothing is sent to the server.

  Ignored by patches, so a re-render cannot clear what is being typed; it
  may stand inside the editor's form, since its typing is kept from the
  form's change event.

      <.editor_find id="doc-find" target_id="doc-text" />
  """

  use Phoenix.Component

  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]

  attr :id, :string, required: true
  attr :target_id, :string, required: true, doc: "The editor's textarea"
  attr :placeholder, :string, default: "Find in text"
  attr :class, :string, default: nil

  def editor_find(assigns) do
    ~H"""
    <span
      id={@id}
      phx-hook="EditorFind"
      phx-update="ignore"
      data-target-id={@target_id}
      class={["inline-flex items-center gap-1.5 font-normal", @class]}
    >
      <span data-find-count class="text-xs tabular-nums text-gray-500 dark:text-gray-400"></span>
      <span class="relative inline-flex items-center">
        <.icon
          name="hero-magnifying-glass"
          class="pointer-events-none absolute left-2 h-3.5 w-3.5 text-gray-400"
        />
        <input
          id={@id <> "-input"}
          type="text"
          placeholder={@placeholder}
          aria-label={@placeholder}
          autocomplete="off"
          spellcheck="false"
          title="Enter for the next match, Shift+Enter for the previous, Esc to clear; Ctrl/Cmd+F in the editor comes here"
          class="alternera-input-xs w-52 pl-7 pr-6"
        />
        <button
          type="button"
          data-find-clear
          hidden
          class="absolute right-1.5 inline-flex items-center text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
          title="Clear"
          aria-label="Clear the find box"
        >
          <.icon name="hero-x-mark" class="h-3.5 w-3.5" />
        </button>
      </span>
    </span>
    """
  end
end
