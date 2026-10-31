defmodule AlterneraProxyWeb.PipelinesLive.Editor.Layout do
  @moduledoc """
  The pipeline editor's frame (`PipelinesLive.Editor`): the Connected
  Exchange box at the top of the Details column
  (`linked_exchange_box/1`), the header row every column opens with
  (`column_header_class/0`), the controls that collapse a column and the
  strip a collapsed column leaves (`column_collapse/1`,
  `column_strip/1`), and the colocated rules that lay the columns out
  per breakpoint (`editor_columns_style/1`).

  Function components only: the editor's events go to the editor, whose
  `myself` the box takes as `myself`.

  ## The Connected Exchange box

  The Connected Exchange box sets the pipeline's `source_exchange_id`: a
  pasted id (Update) that names an exchange the user can read in the
  tenant, the pipeline's last match (Connect last match), or none (Clear).
  Enter in the id box links it as Update does. It changes the editor's
  state at once and is written on save (`Changes.ValidateSourceExchange`,
  `Changes.SnapshotLinkedExchange`).
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.CopyButton, only: [copy_button: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  @doc """
  The Connected Exchange box: markup and classes as the Mock/Spy editor's
  (`TestsLive.Editor.basic_fields_section/1`), plus Connect last match.
  """
  attr :linked_exchange_id, :string, default: nil
  attr :exchange_id_input, :string, default: ""
  attr :saved?, :boolean, required: true
  attr :last_match_exchange_id, :string, default: nil

  attr :opened_exchange_id, :string,
    default: nil,
    doc: "the exchange the editor was opened from, when it is readable"

  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def linked_exchange_box(assigns) do
    ~H"""
    <div
      id={@dom_prefix <> "pipeline-linked-exchange"}
      class="bg-gray-50 dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700"
    >
      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
        Connected Exchange
      </label>
      <%= if @linked_exchange_id do %>
        <div class="flex items-center gap-2 mb-2">
          <span
            id={@dom_prefix <> "pipeline-linked-exchange-id"}
            class="text-sm text-gray-600 dark:text-gray-300 font-mono flex-1 truncate"
          >
            {@linked_exchange_id}
          </span>
          <.copy_button
            id={"#{@dom_prefix}copy-exchange-id-#{@linked_exchange_id}"}
            text={@linked_exchange_id}
            title="Copy exchange ID"
          />
          <%!-- With the Workbench on (the editor is one of its tabs), the
               exchange opens as a tab beside it (`data-workbench-open`). --%>
          <button
            :if={AlterneraProxyWeb.Workbench.enabled?()}
            type="button"
            id={@dom_prefix <> "pipeline-linked-exchange-show"}
            data-workbench-open={"exchange:#{@linked_exchange_id}"}
            title="Show this exchange in a Workbench tab"
            class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
          >
            Show
          </button>
        </div>
      <% else %>
        <p
          id={@dom_prefix <> "pipeline-linked-exchange-none"}
          class="text-sm text-gray-500 dark:text-gray-300 mb-2"
        >
          No exchange connected
        </p>
      <% end %>
      <%!-- Wraps: in a narrow column the buttons go under the input
        instead of past the box's edge, and the input shrinks (min-w-0)
        rather than keeping its intrinsic width. --%>
      <div class="flex flex-wrap gap-2">
        <%!-- Belongs to its own form (`form`), not the pipeline form it
          sits in: Enter here submits that one, which links the id as Update
          does, instead of saving the pipeline. --%>
        <input
          type="text"
          id={@dom_prefix <> "exchange_id_input"}
          form={@dom_prefix <> "pipeline-linked-exchange-form"}
          placeholder="Paste Exchange ID"
          value={@exchange_id_input}
          phx-change="set_exchange_id_input"
          phx-target={@myself}
          name="exchange_id"
          class="alternera-input-sm flex-1 basis-40 min-w-0"
        />
        <div class="flex flex-wrap gap-2">
          <button
            type="button"
            id={@dom_prefix <> "pipeline-linked-exchange-update"}
            phx-click="update_exchange_link"
            phx-target={@myself}
            class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm"
          >
            Update
          </button>
          <button
            :if={@saved?}
            type="button"
            id={@dom_prefix <> "pipeline-linked-exchange-last-match"}
            phx-click="link_last_match"
            phx-target={@myself}
            disabled={is_nil(@last_match_exchange_id)}
            title={
              if @last_match_exchange_id,
                do: "Connect the exchange this pipeline last matched",
                else: "No match in the last day"
            }
            class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm whitespace-nowrap"
          >
            Connect last match
          </button>
          <%= if @linked_exchange_id do %>
            <button
              type="button"
              id={@dom_prefix <> "pipeline-linked-exchange-clear"}
              phx-click="clear_exchange_link"
              phx-target={@myself}
              data-confirm="Clear the connection to this exchange? Its copy goes with it. The preview and the step editors' suggestions will no longer use it."
              class="px-3 py-1 text-sm bg-gray-500 text-white rounded hover:bg-gray-600 transition-colors"
            >
              Clear
            </button>
          <% end %>
        </div>
      </div>
      <p
        :if={@opened_exchange_id && @opened_exchange_id != @linked_exchange_id}
        id={@dom_prefix <> "pipeline-opened-exchange"}
        class="mt-2 text-xs text-gray-600 dark:text-gray-300"
      >
        Opened from exchange
        <code
          id={@dom_prefix <> "pipeline-opened-exchange-id"}
          class="font-mono text-gray-700 dark:text-gray-200"
          title={@opened_exchange_id}
        >{short_exchange_id(@opened_exchange_id)}</code>
        ·
        <button
          type="button"
          id={@dom_prefix <> "pipeline-link-opened-exchange"}
          phx-click="link_opened_exchange"
          phx-target={@myself}
          title="Connect this pipeline to the exchange the editor was opened from"
          class="font-medium text-blue-600 hover:text-blue-800 hover:underline dark:text-blue-400 dark:hover:text-blue-300"
        >
          Connect it
        </button>
      </p>
    </div>
    """
  end

  # An exchange id as the line under the Connected Exchange box shows it: its
  # last eight characters, an ellipsis before them (the full id is the
  # tooltip). The id is a UUIDv7, whose first characters are its time and
  # alike for exchanges recorded minutes apart; its end is random.
  defp short_exchange_id(exchange_id), do: "…" <> String.slice(exchange_id, -8, 8)

  @doc """
  The header row each editor column opens with: tall enough for the two
  activity lines (linked exchange, last match), content at its foot, so
  the first box of every column starts at the same height. It sticks to
  the top of what scrolls the column, opaque on the modal's background:
  under the editor heading (2.5rem, the heading's h-10, below
  `--alternera-editor-top`) where the modal body scrolls, at the top of the column where the column scrolls on its
  own (xl with a preview; the colocated style sets `top: 0` there). z-10
  keeps it over the content scrolling under it; the editor heading is
  z-20, a select's list and CodeMirror's tooltips draw above both.
  The bottom edge marks where content scrolling under the header
  disappears, so a half-hidden label reads as scrolled past, not as
  overlapping text.
  """
  def column_header_class,
    do:
      "min-h-11 flex items-end gap-2 sticky top-[calc(var(--alternera-editor-top,0px)+2.5rem)] z-10 bg-white dark:bg-gray-800 pb-1 border-b border-gray-200 dark:border-gray-700"

  @doc """
  Collapsible columns. The `EditorColumns` hook on `#pipeline-editor`
  keeps the collapsed set in its `data-collapsed` attribute (out of
  patches, remembered per browser); the rules in
  `editor_columns_style/1`'s colocated style decide, per breakpoint,
  which control shows and what the grids look like. Both controls are spans with role="button", not buttons:
  the Details and Pipeline columns sit inside the fieldset a read-only
  member gets disabled, and a disabled fieldset disables every button
  in it, so a <button> could not be pressed to collapse a column that
  is only being read. Each control has a fixed aria-expanded: only the
  one that matches the column's state is displayed.
  """
  attr :column, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :class, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def column_collapse(assigns) do
    ~H"""
    <span
      id={"#{@dom_prefix}pipeline-editor-collapse-#{@column}"}
      role="button"
      tabindex="0"
      data-editor-toggle={@column}
      data-editor-collapse={@column}
      aria-expanded="true"
      aria-controls={"#{@dom_prefix}pipeline-editor-#{@column}-content"}
      aria-label={"Collapse #{@label}"}
      title={"Collapse #{@label}"}
      class={[
        "shrink-0 items-center justify-center w-7 h-7 rounded cursor-pointer text-gray-500 hover:bg-gray-100 hover:text-gray-800 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 dark:text-gray-400 dark:hover:bg-gray-700 dark:hover:text-gray-100",
        @class
      ]}
    >
      <.icon name={@icon} class="w-4 h-4" />
      <span data-editor-collapse-label class="hidden text-xs font-medium">Hide {@label}</span>
    </span>
    """
  end

  @doc """
  The strip a collapsed column leaves (`<column>` in the
  `EditorColumns` hook's `data-collapsed`): its icon and its label set
  vertically, the whole strip a control that expands the column again
  (`column_collapse/1` says why it is a span).
  """
  attr :column, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def column_strip(assigns) do
    ~H"""
    <span
      id={"#{@dom_prefix}pipeline-editor-expand-#{@column}"}
      role="button"
      tabindex="0"
      data-editor-toggle={@column}
      data-editor-strip={@column}
      aria-expanded="false"
      aria-controls={"#{@dom_prefix}pipeline-editor-#{@column}-content"}
      aria-label={"Expand #{@label}"}
      title={"Expand #{@label}"}
      class="sticky top-[calc(var(--alternera-editor-top,0px)+2.5rem)] z-10 w-9 h-[min(24rem,calc(100dvh-20rem))] min-h-32 flex-col items-center gap-3 py-3 rounded-md border cursor-pointer border-gray-200 bg-gray-50 text-gray-600 hover:bg-gray-100 hover:text-gray-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white"
    >
      <.icon name={@icon} class="w-4 h-4 shrink-0" />
      <span class="text-xs font-medium tracking-wide [writing-mode:vertical-rl]">{@label}</span>
    </span>
    """
  end

  @doc """
  The collapsible columns' rules (`column_collapse/1`, `column_strip/1`,
  the EditorColumns hook). A component of its own so the <style> is the
  template's top level: nested in markup, the formatter re-indents a
  phx-no-format block on every run. The rules find the editor by its data
  attributes (`data-pipeline-editor`, `data-editor-fields`,
  `data-editor-with-preview`), not its ids, which carry the Workbench
  pane's prefix (`Workbench.dom_prefix/1`) outside the first pane.
  """
  def editor_columns_style(assigns) do
    ~H"""
    <style :type={AlterneraProxyWeb.ColocatedCSS} phx-no-format>/* Collapsible editor columns (`column_collapse/1`, `column_strip/1`).
       * `data-collapsed` on [data-pipeline-editor] is the EditorColumns hook's,
       * never every column. Each rule below is bound to the breakpoints of
       * one layout: side by side a column collapses to a strip at its side;
       * stacked, a column collapses to a bar across the page, and its
       * control is named (Hide Details); the Preview's is named beside the
       * form too.
       * Columns: Details (settings and conditions), Pipeline (the steps),
       * Preview.
       * The Preview column is always there (empty without an exchange) and
       * the modal is "full" wide whatever is collapsed.
       *   Details | Pipeline (2fr | 3fr) above Preview from lg to xl, form | Preview
       *   from xl (Details over Pipeline in the form, or beside each other
       *   when Preview is collapsed), all three from 2xl.
       * Not in a layer: these must beat the grid utilities on the same
       * elements. 2.25rem is the strip's w-9; 6.5rem two strips, the
       * fieldset's gap-6 and the form column's pr-2. */
      [data-editor-collapse], [data-editor-strip] { display: none; }
      /* A column the host folds (`data-forced-collapsed`) offers no way back. */
      [data-forced-collapsed~="details"] [data-editor-strip="details"],
      [data-forced-collapsed~="details"] [data-editor-collapse="details"],
      [data-forced-collapsed~="preview"] [data-editor-strip="preview"],
      [data-forced-collapsed~="preview"] [data-editor-collapse="preview"] { display: none !important; }

      @media (64rem <= width < 80rem), (width >= 96rem) {
        [data-pipeline-editor] [data-editor-collapse="details"],
        [data-pipeline-editor] [data-editor-collapse="pipeline"] { display: inline-flex; }
      }

      @media (80rem <= width < 96rem) {
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-collapse="details"],
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-collapse="pipeline"] { display: inline-flex; }
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-fields] {
          grid-template-columns: minmax(0, 2fr) minmax(0, 3fr);
        }
      }

      /* Details and Pipeline, wherever they sit side by side. */
      @media (64rem <= width < 80rem), (width >= 96rem) {
        [data-pipeline-editor][data-collapsed~="details"] [data-editor-fields] {
          grid-template-columns: 2.25rem minmax(0, 1fr);
        }
        [data-pipeline-editor][data-collapsed~="pipeline"] [data-editor-fields] {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
        [data-pipeline-editor][data-collapsed~="details"][data-collapsed~="pipeline"] [data-editor-fields] {
          grid-template-columns: 2.25rem 2.25rem;
        }
        [data-pipeline-editor][data-collapsed~="details"] [data-editor-content="details"],
        [data-pipeline-editor][data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        [data-pipeline-editor][data-collapsed~="details"] [data-editor-strip="details"],
        [data-pipeline-editor][data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
      }

      @media (80rem <= width < 96rem) {
        [data-pipeline-editor][data-collapsed~="preview"][data-collapsed~="details"] [data-editor-fields] {
          grid-template-columns: 2.25rem minmax(0, 1fr);
        }
        [data-pipeline-editor][data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-fields] {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
        [data-pipeline-editor][data-collapsed~="preview"][data-collapsed~="details"] [data-editor-content="details"],
        [data-pipeline-editor][data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        [data-pipeline-editor][data-collapsed~="preview"][data-collapsed~="details"] [data-editor-strip="details"],
        [data-pipeline-editor][data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
      }

      /* Preview, beside the form from xl; the form column follows. */
      @media (width >= 80rem) {
        [data-pipeline-editor] [data-editor-collapse="preview"] { display: inline-flex; }
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-content="preview"] { display: none; }
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-strip="preview"] { display: flex; }
      }

      /* The Text layout's YAML stands in for Details and Pipeline: what was
         collapsed in the form does not narrow it. */
      @media (width >= 96rem) {
        [data-pipeline-editor][data-collapsed~="details"] [data-editor-with-preview]:not(:has(> [data-editor-column="text"])),
        [data-pipeline-editor][data-collapsed~="pipeline"] [data-editor-with-preview]:not(:has(> [data-editor-column="text"])) {
          grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
        }
        [data-pipeline-editor][data-collapsed~="details"][data-collapsed~="pipeline"] [data-editor-with-preview]:not(:has(> [data-editor-column="text"])) {
          grid-template-columns: 6.5rem minmax(0, 1fr);
        }
      }

      /* After the 2xl rules: with the preview collapsed, the form takes the row. */
      @media (width >= 80rem) {
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-with-preview] {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
      }

      /* Details over Pipeline: stacked on a narrow screen, and in the form
         column beside an open Preview from xl to 2xl. Each still collapses,
         to a bar across the column (the strip laid flat, its chevrons
         turned to point up and down) rather than a strip at the side. */
      @media (width < 64rem) {
        [data-pipeline-editor] [data-editor-collapse="details"],
        [data-pipeline-editor] [data-editor-collapse="pipeline"] { display: inline-flex; }
        [data-pipeline-editor][data-collapsed~="details"] [data-editor-content="details"],
        [data-pipeline-editor][data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        [data-pipeline-editor][data-collapsed~="details"] [data-editor-strip="details"],
        [data-pipeline-editor][data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
        [data-pipeline-editor] [data-editor-strip="details"],
        [data-pipeline-editor] [data-editor-strip="pipeline"] {
          position: static; width: auto; height: auto; min-height: 0;
          flex-direction: row; padding: 0.5rem 0.75rem;
        }
        [data-pipeline-editor] [data-editor-strip] > :last-child { writing-mode: horizontal-tb; }
        [data-pipeline-editor] [data-editor-collapse="details"] > :first-child,
        [data-pipeline-editor] [data-editor-strip="details"] > :first-child { transform: rotate(90deg); }
        [data-pipeline-editor] [data-editor-collapse="pipeline"] > :first-child,
        [data-pipeline-editor] [data-editor-strip="pipeline"] > :first-child { transform: rotate(-90deg); }
        [data-pipeline-editor] [data-editor-collapse="details"],
        [data-pipeline-editor] [data-editor-collapse="pipeline"] { width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        [data-pipeline-editor] [data-editor-collapse="details"] [data-editor-collapse-label],
        [data-pipeline-editor] [data-editor-collapse="pipeline"] [data-editor-collapse-label] { display: inline; }
      }

      @media (80rem <= width < 96rem) {
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="details"],
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] { display: inline-flex; }
        [data-pipeline-editor]:not([data-collapsed~="preview"])[data-collapsed~="details"] [data-editor-content="details"],
        [data-pipeline-editor]:not([data-collapsed~="preview"])[data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        [data-pipeline-editor]:not([data-collapsed~="preview"])[data-collapsed~="details"] [data-editor-strip="details"],
        [data-pipeline-editor]:not([data-collapsed~="preview"])[data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-strip="details"],
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-strip="pipeline"] {
          position: static; width: auto; height: auto; min-height: 0;
          flex-direction: row; padding: 0.5rem 0.75rem;
        }
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-strip] > :last-child { writing-mode: horizontal-tb; }
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="details"] > :first-child,
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-strip="details"] > :first-child { transform: rotate(90deg); }
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] > :first-child,
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-strip="pipeline"] > :first-child { transform: rotate(-90deg); }
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="details"],
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] { width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="details"] [data-editor-collapse-label],
        [data-pipeline-editor]:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] [data-editor-collapse-label] { display: inline; }
      }

      /* Preview: beside the form from xl to 2xl its control is named too;
         stacked under the form, below xl, it collapses to a bar like the
         others. */
      @media (80rem <= width < 96rem) {
        [data-pipeline-editor] [data-editor-collapse="preview"] { width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        [data-pipeline-editor] [data-editor-collapse="preview"] [data-editor-collapse-label] { display: inline; }
      }

      @media (width < 80rem) {
        [data-pipeline-editor] [data-editor-collapse="preview"] { display: inline-flex; width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        [data-pipeline-editor] [data-editor-collapse="preview"] [data-editor-collapse-label] { display: inline; }
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-content="preview"] { display: none; }
        [data-pipeline-editor][data-collapsed~="preview"] [data-editor-strip="preview"] { display: flex; }
        [data-pipeline-editor] [data-editor-strip="preview"] {
          position: static; width: auto; height: auto; min-height: 0;
          flex-direction: row; padding: 0.5rem 0.75rem;
        }
        [data-pipeline-editor] [data-editor-strip="preview"] > :last-child { writing-mode: horizontal-tb; }
        [data-pipeline-editor] [data-editor-collapse="preview"] > :first-child,
        [data-pipeline-editor] [data-editor-strip="preview"] > :first-child { transform: rotate(-90deg); }
      }

      /* The last expanded column cannot be collapsed. */
      [data-pipeline-editor][data-collapsed~="details"][data-collapsed~="preview"] [data-editor-collapse="pipeline"],
      [data-pipeline-editor][data-collapsed~="pipeline"][data-collapsed~="preview"] [data-editor-collapse="details"],
      [data-pipeline-editor][data-collapsed~="details"][data-collapsed~="pipeline"] [data-editor-collapse="preview"] { display: none; }

    /* Where the form and the preview each scroll on their own, the
       column header rows and the strips stick to the top of their own
       column; below, under the editor heading (2.5rem below `--alternera-editor-top`). */
    @media (width >= 80rem) {
      [data-pipeline-editor] [data-editor-header],
      [data-pipeline-editor] [data-editor-strip] { top: 0; }
    }</style>
    """
  end
end
