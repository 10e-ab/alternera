defmodule AlterneraProxyWeb.Workbench.Switcher do
  @moduledoc """
  The Workbench switcher (`AlterneraProxyWeb.WorkbenchLive`): a panel under
  the header listing Scratch and the user's named Workbenches in the
  page's tenant, with what names, renames or deletes the one shown.

  It opens from the header's Workbench button and from the name button in
  the Workbench's own top bar, both marked `data-workbench-switcher`: the
  `Workbench` hook catches their click and pushes `toggle_switcher`, so a
  click on either never counts as a click away from the panel.
  """
  use Phoenix.Component

  import AlterneraProxyWeb.AlterneraButton, only: [alternera_button: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxyWeb.Components.InputField, only: [input: 1]

  alias Phoenix.LiveView.JS

  @doc """
  The name button in the Workbench's top bar: the Workbench shown, which
  opens the switcher.
  """
  attr :current, :map, default: nil, doc: "the named Workbench shown, or nil for Scratch"
  attr :open?, :boolean, default: false

  def name_button(assigns) do
    ~H"""
    <.alternera_button
      variant="secondary"
      size="xs"
      id="workbench-name"
      data-workbench-switcher
      aria-haspopup="dialog"
      aria-expanded={to_string(@open?)}
      title="Switch, name or rename this Workbench"
      class="max-w-[12rem] shrink-0"
    >
      <.icon name="hero-briefcase" class="size-3.5 mr-1 shrink-0" />
      <span class="truncate">{name(@current)}</span>
      <.icon name="hero-chevron-down" class="size-3 ml-1 shrink-0" />
    </.alternera_button>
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
    doc: "`%{left, top}` in pixels, under the button that opened it; nil for the header's right"

  attr :current, :map, default: nil
  attr :saved, :list, required: true, doc: "`Saved.summary()`s, the latest first"
  attr :held, :list, default: [], doc: "ids shown in another browser tab"
  attr :tab_count, :integer, required: true, doc: "the tabs open now"
  attr :scratch_count, :integer, default: 0, doc: "Scratch's tabs, kept while a named one shows"
  attr :form, :any, default: nil

  def panel(assigns) do
    ~H"""
    <div
      id="workbench-switcher"
      role="dialog"
      aria-label="Workbenches"
      phx-click-away="close_switcher"
      phx-window-keydown="close_switcher"
      phx-key="Escape"
      style={@anchor && "left: #{@anchor.left}px; top: #{@anchor.top}px"}
      class={[
        "alternera-card fixed z-[65] w-80 max-w-[calc(100vw-2rem)] overflow-hidden",
        is_nil(@anchor) && "right-4 top-16"
      ]}
    >
      <div class="flex items-center justify-between border-b border-gray-200 px-4 py-2 dark:border-gray-700">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Workbenches</h2>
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

      <ul id="workbench-switcher-list" class="max-h-80 overflow-y-auto py-1" role="list">
        <li>
          <button
            type="button"
            id="workbench-switch-scratch"
            phx-click="switch"
            phx-value-id="scratch"
            aria-current={if(is_nil(@current), do: "true")}
            class="alternera-menu-item gap-2"
          >
            <.check on={is_nil(@current)} />
            <span class="min-w-0 flex-1 truncate">
              Scratch <span class="text-xs text-gray-500 dark:text-gray-400">· not saved</span>
            </span>
            <.count n={if(is_nil(@current), do: @tab_count, else: @scratch_count)} />
          </button>
        </li>
        <li :for={saved <- @saved}>
          <button
            type="button"
            id={"workbench-switch-#{saved.id}"}
            phx-click="switch"
            phx-value-id={saved.id}
            aria-current={if(current?(@current, saved), do: "true")}
            title={
              if(saved.id in @held,
                do: "Shown in another browser tab; switching here moves it to this one"
              )
            }
            class="alternera-menu-item gap-2"
          >
            <.check on={current?(@current, saved)} />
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

      <div class="border-t border-gray-200 py-1 dark:border-gray-700">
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
              <button
                type="button"
                id="workbench-save-as"
                phx-click="name_form"
                phx-value-kind="name"
                class="alternera-menu-item"
              >
                <%= if @tab_count > 0 do %>
                  <.icon name="hero-bookmark" class="mr-2 size-4" /> Save these tabs as…
                <% else %>
                  <.icon name="hero-plus" class="mr-2 size-4" /> New Workbench…
                <% end %>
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

  attr :on, :boolean, required: true

  defp check(assigns) do
    ~H"""
    <span class="flex size-4 shrink-0 items-center justify-center" aria-hidden="true">
      <.icon :if={@on} name="hero-check" class="size-4 text-blue-600 dark:text-blue-400" />
    </span>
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

  defp current?(nil, _saved), do: false
  defp current?(%{id: id}, %{id: id}), do: true
  defp current?(_current, _saved), do: false

  defp form_label(:rename), do: "New name"
  defp form_label(:new), do: "Name of the new Workbench"
  defp form_label(_name), do: "Name"
end
