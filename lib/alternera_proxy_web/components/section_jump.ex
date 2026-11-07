defmodule AlterneraProxyWeb.Components.SectionJump do
  @moduledoc """
  A short list of a long form's sections, each a button that brings its
  section into view (the Workbench's proxy user editor). Hidden on a
  phone, where the sections simply follow one another.

  A click dispatches `alternera:scroll-into-view` on the section
  (`assets/js/app.js`), which scrolls whatever holds it — the page, or a
  Workbench frame's body — so the section's top is at the top. Nothing goes
  to the server.

  Place it in the first column of a grid whose second column holds the
  sections, for example `grid gap-6 sm:grid-cols-[9rem_minmax(0,1fr)]`.

  ## Example

      <.section_jump id="proxy-user-nav">
        <:item id="proxy-user-nav-sign-in" to="#proxy-user-sign-in">Sign-in</:item>
        <:item id="proxy-user-nav-delete" to="#proxy-user-delete" danger>Delete</:item>
      </.section_jump>
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  attr :id, :string, default: nil
  attr :label, :string, default: "Sections", doc: "the list's accessible name"

  slot :item, required: true do
    attr :id, :string
    attr :to, :string, required: true, doc: "a selector for the section, such as `#its-id`"
    attr :danger, :boolean, doc: "a destructive section (Delete), in red"
  end

  def section_jump(assigns) do
    ~H"""
    <nav
      id={@id}
      aria-label={@label}
      class="hidden sm:block sm:sticky sm:top-0 self-start space-y-0.5"
    >
      <button
        :for={item <- @item}
        type="button"
        id={item[:id]}
        phx-click={JS.dispatch("alternera:scroll-into-view", to: item.to)}
        class={[
          "block w-full text-left px-2 py-1.5 rounded text-sm hover:bg-gray-100 dark:hover:bg-gray-700/60",
          if(item[:danger],
            do: "text-red-700 dark:text-red-300",
            else: "text-gray-600 dark:text-gray-300"
          )
        ]}
      >
        {render_slot(item)}
      </button>
    </nav>
    """
  end
end
