defmodule AlterneraWeb.Components.SideNav do
  @moduledoc """
  A page's own sections, grouped, as the sidebar shows them in place of the
  main menu (`Layouts.app`'s `:sections` slot, `Components.Sidebar`). The
  current entry carries `aria-current="page"`; folded, an entry is its
  `icon`, with its label as the tooltip.

  Each entry is a `<:tab id=… label=… group=… count=…>`, as in
  `<.alternera_tabs>`, so the user guide's coverage registry finds the ids
  in the template the same way (`AlterneraWeb.UserDocs.Coverage`).
  Consecutive entries with the same `group` share a heading (none for the
  group `""`, a short list that needs no heading); an `<:under for=…>` is
  drawn under its entry while that entry is the current one (a spec's
  features under "Features"); `count`, when
  not nil, shows beside the label, and `count_label` says it in full in its
  tooltip and to a screen reader. A row is one line: the "changed" pill of
  an entry with `changed` takes the count's place, and the count is then in
  the pill's tooltip. A pick sends `on_select` (default `switch_tab`) with
  the entry's id as `tab` (`phx-value-tab`), so the page decides whether to
  go, and can ask first while a form holds unsaved changes.

  ## Example

      <:sections title={@tenant.name} kind="Tenant">
        <.side_nav id="tenant-nav" active={@active_tab} label="Tenant sections">
          <:tab id="overview" label="Overview" group="Tenant" icon="hero-home" />
          <:tab id="members" label="Members" group="Tenant" icon="hero-users" count={length(@members)} />
        </.side_nav>
      </:sections>

  With `groups` the groups are the entries: one row each (`<id>-group-<group>`,
  which picks the group's first tab), and the tabs of the group that holds the
  current one listed under it. That is for a page that draws a whole group at
  once and marks the section in view (`PageSections`).

  Ids: the list `<id>`, each entry `<id>-<tab id>`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  attr :id, :string, required: true
  attr :active, :string, required: true, doc: "the current entry's id"
  attr :label, :string, default: "Sections", doc: "the navigation's accessible name"
  attr :on_select, :string, default: "switch_tab", doc: "the event a pick sends"

  attr :numbered, :boolean,
    default: false,
    doc: "G 1–9 pick its entries (`keyboard_shortcuts.js`): the lists of a section, as Live's"

  attr :groups, :list,
    default: nil,
    doc: """
    `%{id, name, icon}` for each group: a row for each group, with the sections of the
    open one under it, instead of headings over all of them
    """

  slot :tab, required: true do
    attr :id, :string, required: true
    attr :label, :string, required: true
    attr :group, :string, required: true
    attr :icon, :string, required: true, doc: "stands for the entry in the folded sidebar"
    attr :count, :any, doc: "a count shown beside the label, kept short; nil shows none"

    attr :count_label, :string,
      doc: "the count in full words, for its tooltip and a screen reader; default the count"

    attr :mark, :atom,
      doc:
        "a dot before the label, as in `<.alternera_tabs>`: `:done` or `:missing`; nil shows none"

    attr :about, :string, doc: "what its tooltip says after the label; why, when `disabled`"
    attr :disabled, :boolean, doc: "cannot be picked now; say why in `about`"

    attr :pills, :list,
      doc: """
      counts that need a word, `%{id, count, word, class}` with a pill's colour
      class: "2 failing", "1 open". Folded, the first one's number is on the icon
      """

    attr :changed, :string,
      doc: "who changed something in it that has not been looked at; nil shows nothing"
  end

  slot :under,
    doc:
      "content under the entry named by `for`, shown while that entry is the current one: links into its section" do
    attr :for, :string, required: true
  end

  def side_nav(assigns) do
    assigns = assign(assigns, :chunks, chunk_groups(assigns.tab))

    ~H"""
    <nav
      id={@id}
      aria-label={@label}
      data-palette-section="Navigation"
    >
      <%!-- The group names its entries in the command palette when two
           share a label (Settings under Configuration and Assistant). --%>
      <div
        :for={{group, tabs} <- @chunks}
        :if={@groups == nil}
        class="alternera-sidebar-group"
        data-palette-scope={group}
      >
        <h2 :if={group != ""}>{group}</h2>
        <ul>
          <li :for={tab <- tabs}>
            <.entry id={@id} tab={tab} active={@active} on_select={@on_select} numbered={@numbered} />
            <%= for under <- @under, under.for == tab.id and tab.id == @active do %>
              <div class="mt-0.5 mb-1 folded:hidden" id={@id <> "-" <> tab.id <> "-under"}>
                {render_slot(under)}
              </div>
            <% end %>
          </li>
        </ul>
      </div>
      <%= for {name, tabs} <- @chunks, group = Enum.find(@groups || [], &(&1.name == name)) do %>
        <% open? = Enum.any?(tabs, &(&1.id == @active)) %>
        <button
          type="button"
          id={@id <> "-group-" <> group.id}
          phx-click={@on_select}
          phx-value-tab={hd(tabs).id}
          aria-expanded={to_string(open?)}
          aria-controls={@id <> "-in-" <> group.id}
          data-open={open?}
          data-palette-exclude
          class="alternera-sidebar-link alternera-sidebar-group-row w-full"
          title={name}
        >
          <.icon name={group.icon} class="w-[18px] h-[18px] shrink-0" />
          <span class="min-w-0 truncate folded:sr-only">{name}</span>
        </button>
        <%!-- A closed group's sections stay in the page, for the palette. --%>
        <ul
          id={@id <> "-in-" <> group.id}
          class="alternera-sidebar-nested"
          hidden={not open?}
          data-palette-collapsed={not open?}
          data-palette-scope={name}
        >
          <li :for={tab <- tabs}>
            <.entry id={@id} tab={tab} active={@active} on_select={@on_select} nested />
          </li>
        </ul>
      <% end %>
    </nav>
    """
  end

  attr :id, :string, required: true
  attr :tab, :map, required: true
  attr :active, :string, required: true
  attr :on_select, :string, required: true
  attr :numbered, :boolean, default: false
  attr :nested, :boolean, default: false

  defp entry(assigns) do
    ~H"""
    <button
      type="button"
      id={@id <> "-" <> @tab.id}
      phx-click={@on_select}
      phx-value-tab={@tab.id}
      data-tab-item={@numbered}
      data-nested-entry={@nested && @tab.id}
      aria-current={if @tab.id == @active, do: "page"}
      class="alternera-sidebar-link w-full"
      data-label={@tab.label}
      title={tooltip(@tab)}
      disabled={@tab[:disabled]}
    >
      <.icon :if={not @nested} name={@tab.icon} class="w-[18px] h-[18px] shrink-0" />
      <span
        :if={@tab[:mark]}
        class="alternera-tab-mark folded:absolute folded:top-1 folded:right-1"
        data-mark={@tab.mark}
        title={
          if @tab.mark == :missing,
            do: "Something required is missing",
            else: "Nothing missing"
        }
      ></span>
      <span class="min-w-0 truncate folded:sr-only">
        {@tab.label}<span :if={@tab[:mark] == :missing} class="sr-only">, something missing</span>
      </span>
      <.icon
        :if={@tab[:changed]}
        name="hero-pencil-solid"
        class="hidden folded:block absolute bottom-0.5 right-0.5 w-3 h-3 text-blue-600 dark:text-blue-300"
      />
      <span
        :if={@tab[:changed]}
        id={@id <> "-" <> @tab.id <> "-changed"}
        class="alternera-pill alternera-pill-round alternera-pill-blue ml-auto shrink-0 folded:sr-only"
        title={
          "#{@tab.changed} changed this" <>
            if(@tab[:count], do: " (#{count_label(@tab)})", else: "")
        }
      >
        changed<span :if={@tab[:count]} class="sr-only">, {count_label(@tab)}</span>
      </span>
      <span
        :for={{pill, index} <- Enum.with_index(@tab[:pills] || [])}
        id={@id <> "-" <> @tab.id <> "-" <> pill.id}
        class={[
          "alternera-pill shrink-0 folded:absolute folded:-top-0.5 folded:-right-0.5 folded:px-1 folded:py-0 folded:text-[10px]",
          pill.class,
          if(index == 0, do: "ml-auto", else: "-ml-1 folded:hidden")
        ]}
      >
        {"#{pill.count} "}<span class="ml-1 folded:sr-only">{pill.word}</span>
      </span>
      <span
        :if={@tab[:count] && !@tab[:changed]}
        class={[
          "ml-auto min-w-0 shrink-[9999] truncate text-xs tabular-nums text-gray-600 dark:text-gray-300",
          if(is_integer(@tab.count) and @tab.count > 0,
            do: "alternera-sidebar-badge",
            else: "folded:sr-only"
          )
        ]}
        title={@tab[:count_label] || (is_binary(@tab.count) && @tab.count)}
      >
        <%= if @tab[:count_label] do %>
          <span aria-hidden="true">{@tab.count}</span><span class="sr-only">{@tab.count_label}</span>
        <% else %>
          {@tab.count}
        <% end %>
      </span>
    </button>
    """
  end

  defp tooltip(%{changed: who, label: label}) when is_binary(who),
    do: "#{label}: #{who} changed this"

  defp tooltip(%{about: about, label: label}) when is_binary(about), do: "#{label}: #{about}"
  defp tooltip(%{label: label}), do: label

  defp count_label(tab), do: tab[:count_label] || to_string(tab.count)

  defp chunk_groups(tabs) do
    tabs
    |> Enum.chunk_by(& &1.group)
    |> Enum.map(fn [first | _] = chunk -> {first.group, chunk} end)
  end
end
