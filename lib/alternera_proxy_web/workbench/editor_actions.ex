defmodule AlterneraProxyWeb.Workbench.EditorActions do
  @moduledoc """
  The save row of a Workbench editor's footer (an API definition, a
  schema, a trigger, a reverse site, a proxy user), drawn as the pipeline
  editor's: **Discard** and **Save** always there for a saved record and
  disabled while nothing changed ("Unsaved changes" beside them while
  something did), Discard in the destructive
  outline and asking first. A record not created yet has no Discard (there
  is nothing to go back to) and its create button stays enabled, since it
  can be created with what the form starts with.

  While there are changes, a reload or a closed browser tab asks first
  (`UnsavedGuard` with `data-reload-only`: the Workbench outlives a
  navigation between pages, so its tabs' changes survive one).

  Ids hang off `id_prefix`: `-unsaved` (while changed), `-discard`, `-save` and `-unsaved-guard`. The tab's own buttons (History)
  go in the inner block, before Discard. The events are the tab's
  `discard` and `save`.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.AlterneraButton, only: [alternera_button: 1]

  attr :id_prefix, :string, required: true
  attr :target, :any, required: true
  attr :dirty?, :boolean, required: true
  attr :saved?, :boolean, default: true, doc: "the record exists: Discard goes back to it"
  attr :can_save?, :boolean, default: true, doc: "false for a reader: no Discard, no Save"
  attr :save_label, :string, default: "Save"
  slot :inner_block

  def editor_actions(assigns) do
    ~H"""
    <div
      :if={@dirty?}
      id={@id_prefix <> "-unsaved-guard"}
      phx-hook="UnsavedGuard"
      data-message="This tab has unsaved changes. Leave anyway?"
      data-reload-only
      class="hidden"
    >
    </div>
    <div class="flex flex-wrap items-center gap-2">
      <span
        :if={@dirty?}
        id={@id_prefix <> "-unsaved"}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        Unsaved changes
      </span>
      {render_slot(@inner_block)}
      <.alternera_button
        :if={@can_save? and @saved?}
        id={@id_prefix <> "-discard"}
        variant="danger-outline"
        disabled={not @dirty?}
        phx-click="discard"
        phx-target={@target}
        data-confirm="Discard your unsaved changes?"
        class="w-full sm:w-auto"
      >
        Discard
      </.alternera_button>
      <.alternera_button
        :if={@can_save?}
        id={@id_prefix <> "-save"}
        disabled={@saved? and not @dirty?}
        phx-click="save"
        phx-target={@target}
        class="w-full sm:w-auto"
      >
        {@save_label}
      </.alternera_button>
    </div>
    """
  end
end
