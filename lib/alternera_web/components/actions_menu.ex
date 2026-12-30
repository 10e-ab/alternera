defmodule AlterneraWeb.Components.ActionsMenu do
  @moduledoc """
  The dropdown menu shell, and the panel a server-toggled popover opens.

  `actions_menu/1` runs on the `ActionsDropdown` hook
  (`assets/js/hooks/actions_dropdown.js`): the hook opens the menu from
  `[data-actions-trigger]`, closes it on a pick and on Escape, and keeps
  `aria-expanded` in step. Dismissal on an outside click is `phx-click-away`
  adding the `hidden` class, never `JS.hide` (see the hook's notes and
  `test/alternera_web/components/dropdown_hook_contract_test.exs`).

  The menu renders inside the monitor's stream rows, where statics travel
  with every row, so the panel's look is the `alternera-menu-panel` class in
  `assets/css/app.css` rather than a utility string here.
  """
  use Phoenix.Component
  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @doc """
  A button that opens a menu of `alternera-menu-item` rows, one `:group` per block
  between dividers.

  ## Examples

      <.actions_menu id={"pipeline_actions_dropdown_\#{pipeline.id}"} palette_scope={pipeline.name}>
        <:group>
          <button type="button" phx-click="delete" phx-value-id={pipeline.id} class="alternera-menu-item alternera-menu-item-danger">
            <.icon name="hero-trash" class="w-4 h-4 mr-2" /> <span>Delete</span>
          </button>
        </:group>
      </.actions_menu>
  """
  attr :id, :string, required: true, doc: "the hook's element; unique per row"

  attr :palette_scope, :string,
    required: true,
    doc:
      "names the row in the command palette, which qualifies each item with it " <>
        "when the page holds more than one menu"

  attr :class, :any,
    default: "relative",
    doc: "the wrapper's layout and position (a string or a class list)"

  attr :width, :string, default: "w-56", doc: "the menu's width class"

  attr :fixed, :boolean,
    default: false,
    doc: "position the menu against the viewport, for a menu inside a clipping ancestor"

  attr :trigger_id, :string, default: nil

  attr :trigger_class, :any,
    default: "alternera-btn alternera-btn-secondary alternera-btn-sm",
    doc: "a string or a class list"

  attr :trigger_title, :string, default: nil, doc: "the trigger's tooltip"

  attr :menu_id, :string, default: nil

  slot :trigger, doc: "the trigger's content; an ellipsis and \"Actions\" by default"

  slot :group, required: true do
    attr :id, :string
  end

  def actions_menu(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="ActionsDropdown"
      phx-click-away={JS.add_class("hidden", to: {:inner, "[data-actions-menu]"})}
      class={["actions-dropdown", @class]}
      data-palette-section="Actions"
      data-palette-scope={@palette_scope}
      data-actions-fixed={@fixed}
      data-no-expand
    >
      <button
        type="button"
        id={@trigger_id}
        data-actions-trigger
        aria-haspopup="true"
        aria-expanded="false"
        class={@trigger_class}
        title={@trigger_title}
        data-no-expand
      >
        <%= if @trigger == [] do %>
          <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
          <span class="ml-1">Actions</span>
        <% else %>
          {render_slot(@trigger)}
        <% end %>
      </button>

      <div
        id={@menu_id}
        data-actions-menu
        class={["hidden alternera-menu-panel", @width, @fixed && "fixed mt-0 z-[9999]"]}
      >
        <div :for={group <- @group} id={group[:id]} class="py-1">
          {render_slot(group)}
        </div>
      </div>
    </div>
    """
  end

  @doc """
  The panel a server-toggled popover opens under its button: render it while
  the popover's assign is true, inside a `relative` wrapper, and close it
  from `on_close`.

  ## Examples

      <div class="relative">
        <button type="button" phx-click="toggle_system_selector">Run System</button>
        <.popover_panel :if={@show_system_selector} on_close="close_system_selector">
          ...
        </.popover_panel>
      </div>
  """
  attr :id, :string, default: nil
  attr :on_close, :any, required: true, doc: "the phx-click-away event or command"
  attr :class, :string, default: nil, doc: "width, height and overflow"
  slot :inner_block, required: true

  def popover_panel(assigns) do
    ~H"""
    <div id={@id} class={["alternera-popover", @class]} phx-click-away={@on_close}>
      {render_slot(@inner_block)}
    </div>
    """
  end
end
