defmodule AlterneraWeb.Search.TableLayoutComponents do
  @moduledoc """
  The Search page's Columns button and the dialog that chooses, edits and
  saves table layouts. The state and the events are
  `AlterneraWeb.Search.TableLayouts`'s.
  """
  use AlterneraWeb, :html

  alias AlterneraWeb.Search.TableLayouts

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :table_layout, :any, required: true
  attr :modified, :boolean, required: true

  @doc "The toolbar button that opens the dialog, naming the layout on screen."
  def columns_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@dom_prefix <> "search-columns-button"}
      phx-click="open_columns_modal"
      title="Choose, order and size the table's columns"
      class="alternera-btn alternera-btn-secondary alternera-btn-sm gap-1"
    >
      <.icon name="hero-view-columns" class="w-3.5 h-3.5" />
      <span>Columns</span>
      <span :if={@table_layout} class="max-w-40 truncate text-gray-500 dark:text-gray-300">
        · {@table_layout.name}
      </span>
      <span
        :if={@modified}
        id={@dom_prefix <> "search-columns-modified"}
        class="text-amber-600 dark:text-amber-400"
        title="Unsaved column changes"
      >
        •
      </span>
    </button>
    """
  end

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :table_layout, :any, required: true
  attr :current_user, :any, required: true

  @doc """
  The toolbar's Save, beside Columns, while the columns on screen differ
  from the layout: it saves into the viewer's own layout, or opens the
  dialog at Save as new (the built-in columns, someone else's layout).
  """
  def save_columns_button(assigns) do
    assigns =
      assign(assigns, :owned?, TableLayouts.owned?(assigns.table_layout, assigns.current_user))

    ~H"""
    <button
      type="button"
      id={@dom_prefix <> "search-columns-save"}
      phx-click="save_table_layout_changes"
      title={
        if @owned?,
          do: "Save the column changes to \"#{@table_layout.name}\"",
          else: "Save the column changes as a new layout"
      }
      class="alternera-btn alternera-btn-primary alternera-btn-sm gap-1"
    >
      <.icon name="hero-check" class="w-3.5 h-3.5" />
      {if @owned?, do: "Save", else: "Save as…"}
    </button>
    """
  end

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :table_layouts, :list, required: true
  attr :table_layout, :any, required: true
  attr :default_id, :string, default: nil
  attr :modified, :boolean, required: true
  attr :columns, :list, required: true, doc: "`TableLayouts.dialog_columns/3`"
  attr :fit, :string, required: true, doc: "`window` or `scroll`"
  attr :fill_key, :string, default: nil, doc: "`TableLayouts.fill_key/3`"
  attr :current_user, :any, required: true
  attr :form, :any, required: true, doc: "the Save as new form"

  attr :save_as, :boolean,
    default: false,
    doc: "opened by the toolbar's Save: the name field has focus"

  @doc "The Columns dialog."
  def columns_modal(assigns) do
    assigns =
      assigns
      |> assign(:owned?, TableLayouts.owned?(assigns.table_layout, assigns.current_user))
      |> assign(:selected_id, assigns.table_layout && assigns.table_layout.id)
      |> assign(:sharing?, TableLayouts.sharing_enabled?())

    ~H"""
    <.alternera_modal
      id={@dom_prefix <> "search-columns-modal"}
      title="Table columns"
      size="2xl"
      on_cancel="cancel_columns_modal"
    >
      <:body>
        <div class="space-y-5">
          <%!-- Opened by the toolbar's Save: naming the layout comes first. --%>
          <.save_as_form
            :if={@save_as}
            dom_prefix={@dom_prefix}
            form={@form}
            sharing?={@sharing?}
            save_as={true}
          />
          <form id={@dom_prefix <> "table-layout-select-form"} phx-change="select_table_layout">
            <div class="flex items-end gap-2">
              <div class="flex-1">
                <.input
                  type="select"
                  id={@dom_prefix <> "table-layout-select"}
                  name="layout_id"
                  label="Layout"
                  value={@selected_id || ""}
                  options={layout_options(@table_layouts, @current_user, @default_id)}
                />
              </div>
              <span
                :if={@modified}
                id={@dom_prefix <> "table-layout-modified"}
                class="alternera-pill alternera-pill-round alternera-pill-amber"
              >
                Unsaved changes
              </span>
            </div>
          </form>

          <div>
            <p class="text-xs text-gray-500 dark:text-gray-300 mb-2">
              Drag the shown columns into order and add or remove columns. Widths
              are set on the table itself, by dragging a column's edge; the
              column marked <.icon name="hero-arrows-right-left" class="w-3 h-3" />
              takes the width the others leave (its width is its minimum; click
              its arrows again for no fill column).
            </p>
            <%!-- Both panes are one height; each list fills what its pane
                 leaves. Available is sorted by label. --%>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <div class="flex flex-col h-96">
                <p class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                  Shown, in order
                </p>
                <ul
                  id={@dom_prefix <> "table-layout-columns"}
                  phx-hook="SortableColumns"
                  class="flex-1 min-h-0 overflow-y-auto divide-y divide-gray-200 dark:divide-gray-700 border border-gray-200 dark:border-gray-700 rounded-md"
                >
                  <li
                    :for={column <- Enum.filter(@columns, & &1.shown?)}
                    id={"#{@dom_prefix}table-layout-column-#{column.key}"}
                    data-key={column.key}
                    data-shown="true"
                    class="table-layout-column flex items-center gap-2 px-3 py-1.5 text-sm bg-white dark:bg-gray-800"
                  >
                    <span class="w-4 drag-handle cursor-grab text-gray-400" aria-hidden="true">
                      <.icon name="hero-bars-2" class="w-4 h-4" />
                    </span>
                    <span class="flex-1 truncate text-gray-900 dark:text-gray-100">
                      {column.label}
                    </span>
                    <button
                      type="button"
                      id={"#{@dom_prefix}table-layout-fill-#{column.key}"}
                      phx-click="set_table_fill"
                      phx-value-key={column.key}
                      aria-pressed={to_string(column.key == @fill_key)}
                      aria-label={"#{column.label} fills the width the other columns leave"}
                      title={
                        if column.key == @fill_key,
                          do:
                            "Fills the width the other columns leave. Click to have no column fill it.",
                          else: "Make this the column that fills the width"
                      }
                      class={[
                        "p-1 rounded",
                        column.key == @fill_key && "text-blue-600 dark:text-blue-400",
                        column.key != @fill_key &&
                          "text-gray-300 hover:text-gray-700 dark:text-gray-600 dark:hover:text-gray-200"
                      ]}
                    >
                      <.icon name="hero-arrows-right-left" class="w-3.5 h-3.5" />
                    </button>
                    <button
                      type="button"
                      id={"#{@dom_prefix}table-layout-up-#{column.key}"}
                      phx-click="move_table_column"
                      phx-value-key={column.key}
                      phx-value-direction="up"
                      disabled={column.first_shown?}
                      aria-label={"Move #{column.label} left"}
                      class="p-1 rounded text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white disabled:opacity-30"
                    >
                      <.icon name="hero-chevron-up" class="w-3.5 h-3.5" />
                    </button>
                    <button
                      type="button"
                      id={"#{@dom_prefix}table-layout-down-#{column.key}"}
                      phx-click="move_table_column"
                      phx-value-key={column.key}
                      phx-value-direction="down"
                      disabled={column.last_shown?}
                      aria-label={"Move #{column.label} right"}
                      class="p-1 rounded text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white disabled:opacity-30"
                    >
                      <.icon name="hero-chevron-down" class="w-3.5 h-3.5" />
                    </button>
                    <button
                      type="button"
                      id={"#{@dom_prefix}table-layout-toggle-#{column.key}"}
                      phx-click="toggle_table_column"
                      phx-value-key={column.key}
                      aria-label={"Remove #{column.label}"}
                      title={"Remove #{column.label}"}
                      class="p-1 rounded text-gray-400 hover:text-red-600 dark:hover:text-red-400"
                    >
                      <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
                    </button>
                  </li>
                </ul>
              </div>

              <div class="flex flex-col h-96">
                <p class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">Available</p>
                <% available = Enum.reject(@columns, & &1.shown?) %>
                <ul
                  id={@dom_prefix <> "table-layout-available"}
                  class="flex-1 min-h-0 overflow-y-auto divide-y divide-gray-200 dark:divide-gray-700 border border-gray-200 dark:border-gray-700 rounded-md"
                >
                  <%= for column <- available do %>
                    <li
                      id={"#{@dom_prefix}table-layout-column-#{column.key}"}
                      data-key={column.key}
                      data-shown="false"
                      class="table-layout-available bg-white dark:bg-gray-800"
                    >
                      <button
                        type="button"
                        id={"#{@dom_prefix}table-layout-toggle-#{column.key}"}
                        phx-click="toggle_table_column"
                        phx-value-key={column.key}
                        title={"Show #{column.label}"}
                        class="w-full flex items-center gap-2 px-3 py-1.5 text-sm text-left text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-700"
                      >
                        <.icon name="hero-plus" class="w-3.5 h-3.5 text-gray-400" />
                        <span class="truncate">{column.label}</span>
                      </button>
                    </li>
                  <% end %>
                  <li
                    :if={available == []}
                    id={@dom_prefix <> "table-layout-available-empty"}
                    class="px-3 py-6 text-center text-sm text-gray-500 dark:text-gray-300"
                  >
                    Every column is shown
                  </li>
                </ul>
              </div>
            </div>
          </div>

          <form id={@dom_prefix <> "table-layout-fit-form"} phx-change="set_table_fit">
            <p class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
              When the columns are wider than the window
            </p>
            <div class="flex flex-col gap-1 text-sm text-gray-700 dark:text-gray-300">
              <label class="inline-flex items-start gap-2">
                <input
                  type="radio"
                  id={@dom_prefix <> "table-layout-fit-window"}
                  name="fit"
                  value="window"
                  checked={@fit == "window"}
                  class="alternera-radio mt-0.5"
                />
                <span>
                  <span class="font-medium">Fit to window</span>
                  <span class="block text-xs text-gray-500 dark:text-gray-300">
                    The columns shrink in proportion, and scroll only past their minimum width.
                  </span>
                </span>
              </label>
              <label class="inline-flex items-start gap-2">
                <input
                  type="radio"
                  id={@dom_prefix <> "table-layout-fit-scroll"}
                  name="fit"
                  value="scroll"
                  checked={@fit == "scroll"}
                  class="alternera-radio mt-0.5"
                />
                <span>
                  <span class="font-medium">Scroll horizontally</span>
                  <span class="block text-xs text-gray-500 dark:text-gray-300">
                    The columns keep their widths; the first one stays in view.
                  </span>
                </span>
              </label>
            </div>
          </form>

          <div class="flex flex-wrap items-center gap-2">
            <button
              :if={@owned? and @modified}
              type="button"
              id={@dom_prefix <> "table-layout-save"}
              phx-click="save_table_layout"
              class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm"
            >
              Save to "{@table_layout.name}"
            </button>
            <button
              :if={@modified}
              type="button"
              id={@dom_prefix <> "table-layout-discard"}
              phx-click="discard_table_layout_changes"
              class="alternera-btn alternera-btn-secondary alternera-btn-sm text-sm"
            >
              Discard changes
            </button>
            <%= if @selected_id == @default_id do %>
              <span
                id={@dom_prefix <> "table-layout-is-default"}
                class="text-xs text-gray-500 dark:text-gray-300"
              >
                <.icon name="hero-star-solid" class="w-3.5 h-3.5 text-amber-500" />
                Opens by default on this page
              </span>
            <% else %>
              <button
                type="button"
                id={@dom_prefix <> "table-layout-set-default"}
                phx-click="set_default_table_layout"
                class="alternera-btn alternera-btn-secondary alternera-btn-sm text-sm"
              >
                <.icon name="hero-star" class="w-3.5 h-3.5" /> Use as my default
              </button>
            <% end %>
            <button
              :if={@owned?}
              type="button"
              id={@dom_prefix <> "table-layout-delete"}
              phx-click="delete_table_layout"
              data-confirm={"Delete the table layout \"#{@table_layout.name}\"? Saved searches that open with it fall back to each viewer's default."}
              class="ml-auto px-3 py-1.5 text-sm font-medium rounded-md text-red-700 dark:text-red-300 hover:bg-red-50 dark:hover:bg-gray-700"
            >
              <.icon name="hero-trash" class="w-3.5 h-3.5" /> Delete
            </button>
          </div>

          <p
            :if={@table_layout && !@owned?}
            id={@dom_prefix <> "table-layout-not-owned"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            This layout is shared by another user. Your changes can be saved as a new layout.
          </p>

          <.save_as_form
            :if={!@save_as}
            dom_prefix={@dom_prefix}
            form={@form}
            sharing?={@sharing?}
            save_as={false}
          />
        </div>
      </:body>
      <:actions>
        <%!-- Changes show on the table as they are made: Use keeps them on
             screen (unsaved until saved), Cancel takes back what changed
             since the dialog opened, or since a save in it. The modal lays
             its actions out right to left: Use is the rightmost. --%>
        <button
          type="button"
          id={@dom_prefix <> "table-layout-use"}
          phx-click="close_columns_modal"
          class="alternera-btn alternera-btn-primary"
        >
          Use
        </button>
        <button
          type="button"
          id={@dom_prefix <> "table-layout-cancel"}
          phx-click="cancel_columns_modal"
          class="inline-flex items-center px-4 py-2 text-sm font-medium text-gray-700 dark:text-gray-300 bg-gray-100 dark:bg-gray-700 hover:bg-gray-200 dark:hover:bg-gray-600 rounded-md transition-colors"
        >
          Cancel
        </button>
      </:actions>
    </.alternera_modal>
    """
  end

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :form, :any, required: true
  attr :sharing?, :boolean, required: true
  attr :save_as, :boolean, required: true

  defp save_as_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id={@dom_prefix <> "table-layout-save-as-form"}
      phx-submit="save_table_layout_as"
      class={[
        "space-y-3",
        @save_as && "border-b border-gray-200 dark:border-gray-700 pb-4",
        !@save_as && "border-t border-gray-200 dark:border-gray-700 pt-4"
      ]}
    >
      <p class="text-sm font-medium text-gray-700 dark:text-gray-300">
        Save as new layout
      </p>
      <.input
        field={@form[:name]}
        type="text"
        placeholder="Layout name"
        required
        maxlength="255"
        autofocus={@save_as}
      />
      <.input
        :if={@sharing?}
        field={@form[:shared]}
        type="checkbox"
        label="Share with all users in this tenant"
      />
      <button
        type="submit"
        id={@dom_prefix <> "table-layout-save-as"}
        class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm"
      >
        Save as new
      </button>
    </.form>
    """
  end

  defp layout_options(layouts, user, default_id) do
    builtin = "Built-in columns" <> if(is_nil(default_id), do: " (your default)", else: "")
    [{builtin, ""} | Enum.map(layouts, &{layout_option_label(&1, user, default_id), &1.id})]
  end

  defp layout_option_label(layout, user, default_id) do
    owner = if TableLayouts.owned?(layout, user), do: nil, else: "shared"
    mine_shared = if TableLayouts.owned?(layout, user) and layout.shared, do: "shared"
    default = if layout.id == default_id, do: "your default"

    case Enum.reject([owner || mine_shared, default], &is_nil/1) do
      [] -> layout.name
      notes -> "#{layout.name} (#{Enum.join(notes, ", ")})"
    end
  end
end
