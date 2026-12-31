defmodule AlterneraWeb.Components.PageHeading do
  @moduledoc """
  A page's name and its opening sentence, for `Layouts.app`'s slots.

  `page_heading/1` goes in `:heading`, in the bar over the page: the way
  back (`crumbs`, what the page belongs to; a section's own page has none),
  the page's `h1`, and after it whatever says more about the name: its
  `<.help_link>`, a state pill. A crumb without a path is words only, for
  what has no page of its own. `page_lede/1` goes in `:lede`, at the top of
  the page, where the sentence is edited in place; one that is only read is
  written in the slot as it is.

  No page writes a heading, crumbs or a "Back to" link itself: the Credo
  check `Alternera.Credo.Check.PageShell` refuses them.
  """
  use Phoenix.Component

  attr :id, :string, default: "page", doc: "the `h1` is `<id>-title`, a crumb `<id>-crumb-<n>`"
  attr :title, :string, required: true

  attr :crumbs, :list,
    default: [],
    doc:
      "what the page belongs to, as the `:heading` slot hands it over: give it to the slot, " <>
        "so that the sidebar's Back to row follows it"

  attr :editable, :boolean, default: false, doc: "the name is edited in place (`InlineEdit`)"
  attr :field, :string, default: "name", doc: "the field an edit saves"
  attr :placeholder, :string, default: "Name"

  attr :private, :boolean,
    default: false,
    doc: "the name is recorded traffic (`data-place-private`, assets/js/assistant_place.js)"

  slot :inner_block, doc: "after the name: its help link, a state"

  # The crumbs' anchors are written out for the reason `Sidebar.nav_link/1`
  # gives: only the href changes with the page's URL.
  def page_heading(assigns) do
    ~H"""
    <div class="alternera-bar-heading" data-place-private={@private}>
      <nav
        :if={@crumbs != []}
        class="alternera-bar-crumbs"
        aria-label="Breadcrumb"
        data-palette-section="Navigation"
      >
        <%= for {{label, path}, index} <- Enum.with_index(@crumbs) do %>
          <span :if={!path}>{label}</span>
          <a
            :if={path}
            id={"#{@id}-crumb-#{index}"}
            href={path}
            title={label}
            data-phx-link="redirect"
            data-phx-link-state="push"
          >{label}</a>
          <i aria-hidden="true">/</i>
        <% end %>
      </nav>
      <h1
        :if={@editable}
        id={"#{@id}-title"}
        class="alternera-bar-title alternera-editable"
        phx-hook="InlineEdit"
        phx-update="ignore"
        data-field={@field}
        data-placeholder={@placeholder}
        aria-label={"#{@placeholder}, edited in place"}
        phx-no-format
      >{@title}</h1>
      <h1 :if={!@editable} id={"#{@id}-title"} class="alternera-bar-title" title={@title}>
        {@title}
      </h1>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :id, :string, required: true, doc: "the sentence is `<id>-lede`"
  attr :text, :string, default: nil
  attr :editable, :boolean, default: false
  attr :field, :string, default: "description", doc: "the field an edit saves"
  attr :placeholder, :string, default: "Say in one sentence what this is."

  def page_lede(assigns) do
    ~H"""
    <p
      :if={@editable}
      id={"#{@id}-lede"}
      class="alternera-editable"
      phx-hook="InlineEdit"
      phx-update="ignore"
      data-field={@field}
      data-placeholder={@placeholder}
      aria-label="One sentence, edited in place"
      phx-no-format
    >{@text}</p>
    <p :if={!@editable && @text} id={"#{@id}-lede"}>{@text}</p>
    """
  end
end
