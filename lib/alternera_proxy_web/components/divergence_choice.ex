defmodule AlterneraProxyWeb.Components.DivergenceChoice do
  @moduledoc """
  *Take theirs* / *Overwrite* for a draft whose document was saved
  elsewhere while it held unsaved changes (`Editing.Session`'s
  divergence), asked once more in place: a pick turns the two buttons into
  a sentence and a Yes/Cancel pair on the same line, so nothing under it
  moves. In the page, not `data-confirm`, which a browser that suppresses
  dialogs answers with an immediate cancel.

  One look and one wording for the pipeline editor's and the tests
  editor's *Saved outside this editor* callouts and the flow's edit bar.
  The host keeps the open question (`confirm`) and answers the events
  `"<events>_confirm_resolve"` (`choice`: `take_theirs`, `overwrite` or
  `cancel`), `"<events>_take_theirs"` and `"<events>_overwrite"`. Ids
  follow `id`: `<id>-resolve-actions`, `<id>-take-theirs`,
  `<id>-overwrite`, `<id>-resolve-confirm`, `<id>-take-theirs-confirm`,
  `<id>-overwrite-confirm` and `<id>-resolve-cancel`.
  """
  use Phoenix.Component

  attr :id, :string, required: true, doc: "the prefix of every id here"
  attr :confirm, :atom, default: nil, doc: ":take_theirs, :overwrite or nil (the two choices)"
  attr :events, :string, required: true, doc: "the events' prefix: editing or flow"
  attr :target, :any, default: nil
  attr :saved_at, :string, default: nil, doc: "when theirs was saved, as the viewer reads it"
  attr :size, :string, default: "sm", values: ~w(sm xs)
  attr :class, :any, default: nil, doc: "the row's layout (margins)"

  def divergence_choice(assigns) do
    ~H"""
    <div
      :if={is_nil(@confirm)}
      id={"#{@id}-resolve-actions"}
      class={["flex items-center gap-2", @class]}
    >
      <button
        type="button"
        id={"#{@id}-take-theirs"}
        phx-click={"#{@events}_confirm_resolve"}
        phx-value-choice="take_theirs"
        phx-target={@target}
        class={["alternera-btn alternera-btn-secondary", "alternera-btn-#{@size}"]}
      >
        Take theirs
      </button>
      <button
        type="button"
        id={"#{@id}-overwrite"}
        phx-click={"#{@events}_confirm_resolve"}
        phx-value-choice="overwrite"
        phx-target={@target}
        class={["alternera-btn alternera-btn-warning", "alternera-btn-#{@size}"]}
      >
        Overwrite
      </button>
    </div>
    <div
      :if={@confirm}
      id={"#{@id}-resolve-confirm"}
      class={["flex items-center gap-2 min-w-0", @class]}
    >
      <span :if={@confirm == :take_theirs} class="min-w-0 truncate">
        Your unsaved changes in this draft will be lost.
      </span>
      <span :if={@confirm == :overwrite} class="min-w-0 truncate">
        Your version replaces the one saved {if @saved_at,
          do: "at #{@saved_at}",
          else: "in the meantime"}; theirs stays in History.
      </span>
      <button
        :if={@confirm == :take_theirs}
        type="button"
        id={"#{@id}-take-theirs-confirm"}
        phx-click={"#{@events}_take_theirs"}
        phx-target={@target}
        class={["alternera-btn alternera-btn-secondary shrink-0", "alternera-btn-#{@size}"]}
      >
        Yes, take theirs
      </button>
      <button
        :if={@confirm == :overwrite}
        type="button"
        id={"#{@id}-overwrite-confirm"}
        phx-click={"#{@events}_overwrite"}
        phx-target={@target}
        class={["alternera-btn alternera-btn-warning shrink-0", "alternera-btn-#{@size}"]}
      >
        Yes, overwrite
      </button>
      <button
        type="button"
        id={"#{@id}-resolve-cancel"}
        phx-click={"#{@events}_confirm_resolve"}
        phx-value-choice="cancel"
        phx-target={@target}
        class={["alternera-btn alternera-btn-outline shrink-0", "alternera-btn-#{@size}"]}
      >
        Cancel
      </button>
    </div>
    """
  end
end
