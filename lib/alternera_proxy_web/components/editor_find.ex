defmodule AlterneraProxyWeb.Components.EditorFind do
  @moduledoc """
  A find box for a code editor (the `LuaEditor` hook on a textarea with
  `data-find="true"`) or, with `mode="text"`, for an element's rendered text
  (a body's `<pre>`), or with `mode="textarea"` for a plain textarea beside a
  `find_mirror/1`: every match is marked, Enter and Shift+Enter step
  through them, Escape or the × clears the box, and Ctrl/Cmd+F in an editor
  comes here with the selected text. See the `EditorFind` hook.
  Client-side only; nothing is sent to the server.

  The box is the editor package's (`AlterneraProxy.Plugin.Editor.editor_find/1`),
  so a plugin's step editor draws the same one; the attributes are the same.

      <.editor_find id="doc-find" target_id="doc-text" />
  """

  use Phoenix.Component

  alias AlterneraProxy.Plugin.Editor

  attr :id, :string, required: true
  attr :target_id, :string, required: true, doc: "The editor's textarea, or the text's element"
  attr :mode, :string, default: "editor", values: ["editor", "text", "textarea"]
  attr :placeholder, :string, default: "Find in text"
  attr :class, :string, default: nil
  attr :input_class, :string, default: "w-52", doc: "The input's width"

  def editor_find(assigns), do: Editor.editor_find(assigns)

  @doc "The marks layer of a `mode=\"textarea\"` box: see `AlterneraProxy.Plugin.Editor.find_mirror/1`."
  attr :for, :string, required: true

  def find_mirror(assigns), do: Editor.find_mirror(assigns)
end
