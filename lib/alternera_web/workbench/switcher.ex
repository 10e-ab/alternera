defmodule AlterneraWeb.Workbench.Switcher do
  @moduledoc """
  The Workbench switcher (`AlterneraWeb.WorkbenchLive`): a panel under
  the header listing No Workbench, Scratch and the user's named Workbenches
  in the page's tenant, with what names, renames or deletes the one shown.

  It opens from the header's Workbench button and from the name button in
  the Workbench's own top bar, both marked `data-workbench-switcher`: the
  `Workbench` hook catches their click and pushes `toggle_switcher`, so a
  click on either never counts as a click away from the panel.

  With No Workbench chosen it also opens from an item page's Open in
  Workbench (`ItemLink.open_in_workbench/1`), as the question which
  Workbench the item opens in (`item?`): the Workbenches and New Workbench
  alone, and the one picked opens it.
  """
  use Phoenix.Component

  import AlterneraWeb.AlterneraButton, only: [alternera_button: 1]
  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.Components.InputField, only: [input: 1]

  alias Phoenix.LiveView.JS

  @doc """
  The name button in the Workbench's top bar: the Workbench shown, which
  opens the switcher. Where the bar is narrow its name is in the tooltip only.
  """
  attr :current, :map, default: nil, doc: "the named Workbench shown, or nil for Scratch"
  attr :open?, :boolean, default: false

  def name_button(assigns) do
    ~H"""
    <%!-- Not an `alternera-btn`: it takes the box of the tabs beside it
         (`tab_strip`: text-xs, px-2 py-1, a border) so the tab row reads
         as one row of the same height, which the xs button is not. --%>
    <button
      type="button"
      id="workbench-name"
      data-workbench-switcher
      aria-haspopup="dialog"
      aria-expanded={to_string(@open?)}
      title={name(@current) <> ": switch, name or rename this Workbench"}
      data-palette-label={"Workbenches (" <> name(@current) <> ")"}
      class="flex max-w-[12rem] shrink-0 items-center gap-1 rounded border border-gray-200 bg-white px-2 py-1 text-xs font-medium text-gray-700 hover:bg-gray-50 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700"
    >
      <.icon name="hero-briefcase" class="size-3.5 shrink-0" />
      <span class="alternera-bar-label truncate">{name(@current)}</span>
      <.icon name="hero-chevron-down" class="size-3 shrink-0" />
    </button>
    """
  end

  @doc "The name of the Workbench shown: its own, or Scratch."
  def name(nil), do: "Scratch"
  def name(%{name: name}), do: name

  @doc """
  The panel. `mode` is `:menu`, or `{:form, kind}` while a name is typed:
  `:name` names the Workbench shown (Scratch, which becomes a named one),
  `:new` starts a named one with no tab, `:rename` renames the one shown.
  """
  attr :mode, :any, required: true

  attr :anchor, :map,
    default: nil,
    doc:
      "`%{left, top}` in pixels, under the button that opened it, or `%{left, bottom}`, above it; nil for the window's bottom left"

  attr :item?, :boolean, default: false, doc: "asks which Workbench an item's page opens in"
  attr :current, :map, default: nil
  attr :none?, :boolean, default: false, doc: "No Workbench is chosen: items open as pages"
  attr :saved, :list, required: true, doc: "`Saved.summary()`s, the latest first"
  attr :held, :list, default: [], doc: "ids shown in another browser tab"
  attr :tab_count, :integer, required: true, doc: "the tabs open now"
  attr :scratch_count, :integer, default: 0, doc: "Scratch's tabs, kept while a named one shows"

  attr :tabs_shown?, :boolean,
    default: true,
    doc: "the Workbench is on screen (not minimised): only then does Save these tabs offer them"

  attr :form, :any, default: nil

  def panel(assigns) do
    ~H"""
    <div
      id="workbench-switcher"
      role="dialog"
      aria-label={title(@item?)}
      phx-click-away="close_switcher"
      phx-window-keydown="close_switcher"
      phx-key="Escape"
      style={@anchor && anchor_style(@anchor)}
      class={[
        "alternera-card fixed z-[65] flex w-80 max-w-[calc(100vw-2rem)] flex-col overflow-y-auto",
        is_nil(@anchor) && "left-4 bottom-4 max-h-[calc(100dvh-2rem)]"
      ]}
    >
      <div class="flex shrink-0 items-center justify-between border-b border-gray-200 px-4 py-2 dark:border-gray-700">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">{title(@item?)}</h2>
        <button
          type="button"
          id="workbench-switcher-close"
          phx-click="close_switcher"
          aria-label="Close"
          class="alternera-icon-btn"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>

      <ul id="workbench-switcher-list" class="max-h-80 min-h-20 overflow-y-auto py-1" role="list">
        <%!-- A row's click makes that Workbench the active one and opens
             it. Its tick only makes it the active one: the frame stays as
             it was, open or minimised, and what is opened next lands
             there. --%>
        <li
          :if={not @item?}
          class="mb-1 flex items-center border-b border-gray-200 pb-1 dark:border-gray-700"
        >
          <.tick
            id="workbench-activate-none"
            target="none"
            name="No Workbench"
            on={@none?}
            label="Select No Workbench"
          />
          <button
            type="button"
            id="workbench-switch-none"
            phx-click="switch"
            phx-value-id="none"
            aria-current={if(@none?, do: "true")}
            title="Open items as pages instead of tabs"
            data-palette-label="No Workbench: open items as pages"
            class="alternera-menu-item min-w-0 flex-1 gap-2 pl-1"
          >
            <span class="min-w-0 flex-1">
              No Workbench
              <span class="block text-xs text-gray-500 dark:text-gray-400">Items open as pages</span>
            </span>
          </button>
        </li>
        <li class="flex items-center">
          <.tick
            :if={not @item?}
            id="workbench-activate-scratch"
            target="scratch"
            name="Scratch"
            on={scratch?(@current, @none?)}
          />
          <button
            type="button"
            id="workbench-switch-scratch"
            phx-click="switch"
            phx-value-id="scratch"
            aria-current={if(scratch?(@current, @none?), do: "true")}
            title="Open Scratch"
            data-palette-label="Open Workbench: Scratch"
            class={["alternera-menu-item min-w-0 flex-1 gap-2", not @item? && "pl-1"]}
          >
            <span class="min-w-0 flex-1 truncate">
              Scratch <span class="text-xs text-gray-500 dark:text-gray-400">· not saved</span>
            </span>
            <.count n={if(scratch?(@current, @none?), do: @tab_count, else: @scratch_count)} />
          </button>
        </li>
        <li :for={saved <- @saved} class="flex items-center">
          <.tick
            :if={not @item?}
            id={"workbench-activate-#{saved.id}"}
            target={saved.id}
            name={saved.name}
            on={current?(@current, saved)}
            held?={saved.id in @held}
          />
          <button
            type="button"
            id={"workbench-switch-#{saved.id}"}
            phx-click="switch"
            phx-value-id={saved.id}
            aria-current={if(current?(@current, saved), do: "true")}
            title={
              if(saved.id in @held,
                do: "Shown in another browser tab; opening it here moves it to this one",
                else: "Open #{saved.name}"
              )
            }
            data-palette-label={"Open Workbench: #{saved.name}"}
            class={["alternera-menu-item min-w-0 flex-1 gap-2", not @item? && "pl-1"]}
          >
            <span class="min-w-0 flex-1 truncate font-medium">{saved.name}</span>
            <span
              :if={saved.id in @held}
              class="shrink-0 text-xs text-gray-500 dark:text-gray-400"
            >
              other tab
            </span>
            <.count n={if(current?(@current, saved), do: @tab_count, else: saved.tabs)} />
          </button>
        </li>
      </ul>

      <div class="shrink-0 border-t border-gray-200 py-1 dark:border-gray-700">
        <%= case @mode do %>
          <% {:form, kind} -> %>
            <.form
              for={@form}
              id="workbench-name-form"
              phx-submit="save_name"
              phx-change="validate_name"
              class="px-4 py-2"
            >
              <input type="hidden" name="kind" value={kind} />
              <.input
                field={@form[:name]}
                type="text"
                label={form_label(kind)}
                control_size="sm"
                maxlength="60"
                autocomplete="off"
                phx-mounted={JS.focus()}
              />
              <div class="mt-2 flex justify-end gap-2">
                <.alternera_button
                  variant="secondary"
                  size="sm"
                  id="workbench-name-cancel"
                  phx-click="switcher_menu"
                >
                  Cancel
                </.alternera_button>
                <.alternera_button type="submit" size="sm" id="workbench-name-save">
                  {if(kind == :rename, do: "Rename", else: "Save")}
                </.alternera_button>
              </div>
            </.form>
          <% _menu -> %>
            <%= if @current do %>
              <button
                type="button"
                id="workbench-rename"
                phx-click="name_form"
                phx-value-kind="rename"
                class="alternera-menu-item"
              >
                <.icon name="hero-pencil" class="mr-2 size-4" /> Rename {@current.name}…
              </button>
              <button
                type="button"
                id="workbench-new"
                phx-click="name_form"
                phx-value-kind="new"
                class="alternera-menu-item"
              >
                <.icon name="hero-plus" class="mr-2 size-4" /> New Workbench…
              </button>
              <button
                type="button"
                id="workbench-delete"
                phx-click="delete_workbench"
                data-confirm={"Delete the Workbench #{@current.name}? Its tabs stay open, in Scratch."}
                class="alternera-menu-item alternera-menu-item-danger"
              >
                <.icon name="hero-trash" class="mr-2 size-4" /> Delete {@current.name}
              </button>
            <% else %>
              <%!-- With tabs open, Scratch offers both: name it with its
                   tabs, or start an empty named one and keep Scratch's tabs
                   aside. Empty, naming it is the same as a new one. Save
                   these tabs shows only while the tabs are on screen, not
                   from the header with the Workbench minimised. --%>
              <button
                :if={@tab_count > 0 and @tabs_shown?}
                type="button"
                id="workbench-save-as"
                phx-click="name_form"
                phx-value-kind="name"
                class="alternera-menu-item"
              >
                <.icon name="hero-bookmark" class="mr-2 size-4" /> Save these tabs as…
              </button>
              <button
                type="button"
                id="workbench-new"
                phx-click="name_form"
                phx-value-kind={if(@tab_count > 0 or @none?, do: "new", else: "name")}
                class="alternera-menu-item"
              >
                <.icon name="hero-plus" class="mr-2 size-4" /> New Workbench…
              </button>
              <p class="px-4 pb-2 pt-1 text-xs text-gray-500 dark:text-gray-400">
                A named Workbench keeps its tabs as you change them, to come back to later.
              </p>
            <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :target, :string, required: true
  attr :name, :string, required: true
  attr :on, :boolean, required: true, doc: "the active Workbench"
  attr :held?, :boolean, default: false, doc: "shown in another browser tab"
  attr :label, :string, default: nil, doc: "its name, where a Workbench's does not fit"

  # A row's tick: makes the Workbench the active one without opening it. A
  # check on the active one, an empty ring on the others.
  defp tick(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="switch"
      phx-value-id={@target}
      phx-value-activate="true"
      aria-pressed={to_string(@on)}
      aria-label={@label || "Make #{@name} the active Workbench without opening it"}
      title={
        cond do
          @label -> if(@on, do: "Selected", else: @label)
          @on -> "The active Workbench"
          @held? -> "Shown in another browser tab; making it active moves it to this one"
          true -> "Make #{@name} active without opening it"
        end
      }
      class="alternera-icon-btn ml-1 shrink-0"
    >
      <.icon :if={@on} name="hero-check" class="size-4 text-blue-600 dark:text-blue-400" />
      <span
        :if={!@on}
        class="m-0.5 size-3 rounded-full border border-gray-400 dark:border-gray-500"
        aria-hidden="true"
      ></span>
    </button>
    """
  end

  attr :n, :integer, required: true

  defp count(assigns) do
    ~H"""
    <span class="shrink-0 text-xs tabular-nums text-gray-500 dark:text-gray-400">
      {@n} {if(@n == 1, do: "tab", else: "tabs")}
    </span>
    """
  end

  defp title(true), do: "Open in Workbench"
  defp title(false), do: "Workbenches"

  defp scratch?(current, none?), do: is_nil(current) and not none?

  defp current?(nil, _saved), do: false
  defp current?(%{id: id}, %{id: id}), do: true
  defp current?(_current, _saved), do: false

  defp form_label(:rename), do: "New name"
  defp form_label(:new), do: "Name of the new Workbench"
  defp form_label(_name), do: "Name"

  # The height ends 1rem from the window's far edge: the list scrolls in
  # what is left.
  defp anchor_style(%{left: left, bottom: bottom}),
    do: "left: #{left}px; bottom: #{bottom}px; max-height: calc(100dvh - #{bottom}px - 1rem)"

  defp anchor_style(%{left: left, top: top}),
    do: "left: #{left}px; top: #{top}px; max-height: calc(100dvh - #{top}px - 1rem)"
end
