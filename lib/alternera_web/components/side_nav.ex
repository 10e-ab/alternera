defmodule AlterneraWeb.Components.SideNav do
  @moduledoc """
  A page's grouped navigation (the tenant page): a card down the left side
  on a wide screen, sticky under the top bar and drawn like the user
  guide's page list (`DocsLive`), and a `<select>` above the content on a
  phone. The current entry carries `aria-current="page"`.

  Each entry is a `<:tab id=… label=… group=… count=…>`, as in
  `<.alternera_tabs>`, so the user guide's coverage registry finds the ids
  in the template the same way (`AlterneraWeb.UserDocs.Coverage`).
  Consecutive entries with the same `group` share a heading (none for the
  group `""`, a short list that needs no heading); an `<:under for=…>` is
  drawn under its entry while that entry is the current one (a spec's
  features under "Features"); `count`, when
  not nil, shows beside the label. A pick sends `on_select` (default
  `switch_tab`) with the entry's id as `tab`, from the list
  (`phx-value-tab`) and from the select (its `name`), so the page decides
  whether to go, and can ask first while a form holds unsaved changes.

  Place it in the first column of a two-column grid, for example
  `lg:grid lg:grid-cols-[15rem_minmax(0,1fr)] lg:gap-6`.

  ## Example

      <.side_nav id="tenant-nav" active={@active_tab} label="Tenant sections">
        <:tab id="overview" label="Overview" group="Tenant" />
        <:tab id="members" label="Members" group="Tenant" count={length(@members)} />
      </.side_nav>

  Ids: the list `<id>`, each entry `<id>-<tab id>`, the select `<id>-select`.
  """

  use Phoenix.Component

  attr :id, :string, required: true
  attr :active, :string, required: true, doc: "the current entry's id"
  attr :label, :string, default: "Sections", doc: "the navigation's accessible name"
  attr :on_select, :string, default: "switch_tab", doc: "the event a pick sends"

  slot :tab, required: true do
    attr :id, :string, required: true
    attr :label, :string, required: true
    attr :group, :string, required: true
    attr :count, :any, doc: "a count shown beside the label; nil shows none"

    attr :mark, :atom,
      doc:
        "a dot before the label, as in `<.alternera_tabs>`: `:done` or `:missing`; nil shows none"

    attr :changed, :string,
      doc: "who changed something in it that has not been looked at; nil shows nothing"
  end

  slot :under,
    doc:
      "content under the entry named by `for`, shown while that entry is the current one: links into its section" do
    attr :for, :string, required: true
  end

  def side_nav(assigns) do
    assigns = assign(assigns, :groups, chunk_groups(assigns.tab))

    ~H"""
    <form id={@id <> "-select-form"} phx-change={@on_select} class="mb-4 lg:hidden">
      <label for={@id <> "-select"} class="sr-only">{@label}</label>
      <select id={@id <> "-select"} name="tab" class="alternera-input w-full">
        <optgroup :for={{group, tabs} <- @groups} label={group}>
          <option :for={tab <- tabs} value={tab.id} selected={tab.id == @active}>
            {tab.label}{if tab[:count], do: " (#{tab.count})"}{if tab[:changed], do: " · changed"}
          </option>
        </optgroup>
      </select>
    </form>

    <nav
      id={@id}
      aria-label={@label}
      data-palette-section="Navigation"
      class="alternera-card hidden lg:block sticky top-20 max-h-[calc(100dvh-6.5rem)] overflow-y-auto p-3"
    >
      <%!-- The group names its entries in the command palette when two
           share a label (Settings under Configuration and Assistant). --%>
      <div :for={{group, tabs} <- @groups} class="mb-5 last:mb-0" data-palette-scope={group}>
        <h2
          :if={group != ""}
          class="px-2 mb-1 text-xs font-semibold uppercase tracking-wider text-gray-500 dark:text-gray-400"
        >
          {group}
        </h2>
        <ul class="space-y-0.5">
          <li :for={tab <- tabs}>
            <button
              type="button"
              id={@id <> "-" <> tab.id}
              phx-click={@on_select}
              phx-value-tab={tab.id}
              aria-current={if tab.id == @active, do: "page"}
              class="alternera-sidenav-item"
            >
              <span class="inline-flex min-w-0 items-center gap-1.5">
                <span
                  :if={tab[:mark]}
                  class="alternera-tab-mark"
                  data-mark={tab.mark}
                  title={
                    if tab.mark == :missing,
                      do: "Something required is missing",
                      else: "Nothing missing"
                  }
                ></span>
                <span class="truncate">
                  {tab.label}<span :if={tab[:mark] == :missing} class="sr-only">, something missing</span>
                </span>
              </span>
              <span
                :if={tab[:changed]}
                id={@id <> "-" <> tab.id <> "-changed"}
                class="alternera-pill alternera-pill-round alternera-pill-blue ml-auto shrink-0"
                title={"#{tab.changed} changed this"}
              >
                changed
              </span>
              <span
                :if={tab[:count]}
                class="ml-auto text-xs tabular-nums text-gray-600 dark:text-gray-400"
              >
                {tab.count}
              </span>
            </button>
            <%= for under <- @under, under.for == tab.id and tab.id == @active do %>
              <div class="mt-0.5 mb-1" id={@id <> "-" <> tab.id <> "-under"}>
                {render_slot(under)}
              </div>
            <% end %>
          </li>
        </ul>
      </div>
    </nav>
    """
  end

  defp chunk_groups(tabs) do
    tabs
    |> Enum.chunk_by(& &1.group)
    |> Enum.map(fn [first | _] = chunk -> {first.group, chunk} end)
  end
end
