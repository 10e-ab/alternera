defmodule AlterneraProxyWeb.Components.AlterneraDetailsView do
  @moduledoc """
  Reusable components for rendering expanded detail views.

  Provides composable building blocks for consistent expanded row content:
  - `details_grid` - Two-column responsive layout
  - `details_section` - Titled section with optional actions
  - `details_field` - Label-value pair with copy/filter support
  - `details_kv_list` - Key-value list (headers, query params)
  - `details_loading` - Loading state with spinner

  ## Body Display Components

  For rendering request/response bodies with full features:
  - `body_display` - Main orchestrator for body content
  - `body_truncation_warning` - Truncation/file storage warnings
  - `body_text_display` - Text content with prettify controls
  - `body_binary_display` - Hex preview for binary content

  These components follow the patterns established in HttpExchangeComponents
  and are designed to work with the CopyContent JS hook and AdvancedSearch
  filter buttons.
  """

  use Phoenix.Component
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.CopyButton, only: [copy_button: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [section_toggle: 1]

  alias AlterneraProxy.DataMasker
  alias AlterneraProxyWeb.Components.EditorFind
  alias AlterneraProxyWeb.Components.MaskedValue
  alias AlterneraProxyWeb.HtmlFormatter
  alias AlterneraProxyWeb.JsonFormatter
  alias AlterneraProxyWeb.XmlFormatter
  alias Phoenix.LiveView.JS

  import AlterneraProxyWeb.Components.AdvancedSearch, only: [filter_buttons: 1]

  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @doc """
  Renders a responsive two-column grid layout for detail content.

  ## Attributes

    * `class` - Additional CSS classes
    * `cols` - Number of columns on large screens (default: 2)

  ## Slots

    * `inner_block` - The grid content (required)

  ## Examples

      <.details_grid>
        <.details_section title="Request">...</.details_section>
        <.details_section title="Response">...</.details_section>
      </.details_grid>
  """
  attr :class, :string, default: nil
  attr :cols, :integer, default: 2

  slot :inner_block, required: true

  def details_grid(assigns) do
    grid_class =
      case assigns.cols do
        1 -> "grid-cols-1"
        2 -> "grid-cols-1 lg:grid-cols-2"
        3 -> "grid-cols-1 lg:grid-cols-3"
        _ -> "grid-cols-1 lg:grid-cols-2"
      end

    assigns = assign(assigns, :grid_class, grid_class)

    ~H"""
    <div class={["grid gap-6", @grid_class, @class]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  Renders a titled section with optional header actions.

  ## Attributes

    * `title` - Section title (required)
    * `id` - DOM ID for the section
    * `class` - Additional CSS classes

  ## Slots

    * `actions` - Optional header actions (buttons, dropdowns)
    * `inner_block` - Section content (required)

  ## Examples

  ```heex
  <.details_section title="Request">
    <:actions>
      <.actions_dropdown exchange={@exchange} />
    </:actions>

    <.details_field label="URL" value={@url} />
  </.details_section>
  ```
  """
  attr :title, :string, required: true
  attr :id, :string, default: nil
  attr :class, :string, default: nil

  attr :collapsible, :boolean,
    default: false,
    doc: "Make the title toggle content on click. Requires :id."

  attr :toggle_event, :string,
    default: nil,
    doc:
      "Server event sent on title click (with phx-value-group). When nil, toggling is client-side (JS.toggle). In server mode the content to hide must carry data-details-group-content=<group> and be hidden via a [data-collapsed-groups] ancestor OUTSIDE any LiveView stream (stream rows don't re-render on assign changes) — see the colocated <style> block in HttpExchangeComponents.http_exchange_details/1."

  attr :toggle_target, :any, default: nil
  attr :group, :string, default: nil, doc: "Group key sent as phx-value-group."

  attr :toggle_to, :string,
    default: nil,
    doc:
      "Client mode only: DOM id the title JS-toggles instead of the section's own content wrapper."

  slot :actions
  slot :inner_block, required: true

  def details_section(assigns) do
    # `data-palette-scope`: the command palette tells apart two entries of
    # the same name by it (Request's and Response's "Copy all Headers").
    ~H"""
    <div id={@id} class={["space-y-4", @class]} data-palette-scope={@title}>
      <div class="flex items-center justify-between">
        <h2 :if={!@collapsible} class="font-semibold text-gray-900 dark:text-white border-b pb-2">
          {@title}
        </h2>
        <h2 :if={@collapsible} class="font-semibold text-gray-900 dark:text-white">
          <button
            type="button"
            phx-click={
              section_toggle_js(
                @toggle_event,
                @toggle_to || "#{@id}-content",
                "#{@id}-chevron",
                @group,
                @title
              )
            }
            phx-target={@toggle_target}
            phx-value-group={@group}
            phx-hook={@toggle_event && "CollapseLabel"}
            id={@toggle_event && "#{@id}-toggle"}
            aria-expanded={section_aria_expanded(@toggle_event)}
            aria-label={section_static_label(@toggle_event, @title)}
            title={section_static_label(@toggle_event, @title)}
            data-details-group-toggle={@toggle_event && @group}
            data-collapse-label={"Collapse #{@title}"}
            data-expand-label={"Expand #{@title}"}
            class="inline-flex items-center gap-1.5 cursor-pointer rounded p-1 -m-1 hover:bg-gray-50 dark:hover:bg-gray-700 transition-colors"
            data-no-expand="true"
          >
            <.icon
              id={"#{@id}-chevron"}
              name="hero-chevron-down"
              data-details-group-chevron={@toggle_event && @group}
              class="delayed-spin w-4 h-4 text-gray-500 dark:text-gray-300 transition-transform duration-150"
            />
            {@title}
          </button>
        </h2>
        <div :if={@actions != []} class="pb-2">
          {render_slot(@actions)}
        </div>
      </div>

      <div id={if @collapsible && !@toggle_to, do: "#{@id}-content"} class="space-y-3">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  # Client mode: JS-toggle the content + chevron and flip aria-expanded plus the
  # Collapse/Expand naming on the clicked button (the default JS target).
  defp section_toggle_js(nil, content_id, chevron_id, _group, label) do
    JS.toggle(to: "##{content_id}")
    |> JS.toggle_class("-rotate-90", to: "##{chevron_id}")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"})
    |> toggle_collapse_naming(label, nil)
  end

  # Ungrouped server mode: emit the event and flip the naming on the clicked
  # button. These sections (the filter panel, the Observatory trends pane) keep
  # their collapsed state in an assign of their own rather than in the
  # [data-collapsed-groups] ancestor, so the hook cannot derive a label for them
  # and this client-side flip is the only thing that names them.
  defp section_toggle_js(event, _content_id, _chevron_id, nil = _group, label) do
    JS.push(event) |> toggle_collapse_naming(label, nil)
  end

  # Grouped server mode: a plain event name, not a JS command. `phx-value-group`
  # already carries the group, so the serialised command added nothing the
  # button did not already say — and it was expensive, because a serialised
  # command is an attribute value: every `"` in its JSON becomes `&quot;`. The
  # two naming toggles pushed each of these past 500 bytes, and an expanded
  # exchange renders seven of them, every time it is expanded.
  #
  # The naming now comes from the CollapseLabel hook alone, which derives it
  # from the authoritative [data-collapsed-groups] ancestor. That costs a round
  # trip the client-side flip did not, but it puts the label in step with the
  # content and chevron, which were always waiting for that round trip anyway.
  defp section_toggle_js(event, _content_id, _chevron_id, _group, _label), do: event

  # aria-label feeds the command palette, title feeds the tooltip; both read
  # "Collapse X" while expanded and "Expand X" while collapsed.
  defp toggle_collapse_naming(js, label, to) do
    collapse = "Collapse #{label}"
    expand = "Expand #{label}"
    opts = if to, do: [to: to], else: []

    js
    |> JS.toggle_attribute({"aria-label", collapse, expand}, opts)
    |> JS.toggle_attribute({"title", collapse, expand}, opts)
  end

  # Server mode renders no aria-expanded: the button sits inside a LiveView
  # stream row that never re-renders on assign changes, so any rendered value
  # would go stale on the first toggle. A grouped toggle gets one from the
  # CollapseLabel hook instead, derived from the same [data-collapsed-groups]
  # ancestor as its label. An ungrouped one keeps none — its collapsed state is
  # an assign of the owning LiveView, which the hook cannot see.
  # Client mode starts expanded.
  defp section_aria_expanded(nil = _toggle_event), do: "true"
  defp section_aria_expanded(_event), do: nil

  # Same reason for the naming: server mode leaves it to the CollapseLabel hook,
  # which reads the live collapsed set off the [data-collapsed-groups] ancestor.
  defp section_static_label(nil = _toggle_event, label), do: "Collapse #{label}"
  defp section_static_label(_event, _label), do: nil

  @doc """
  Renders a collapsible field group inside a details_section: a sub-heading
  (styled like the section title) that toggles its content on click.

  With `toggle_event` set, the toggle is server-driven (the event receives
  `phx-value-group`) and visibility is controlled by a `[data-collapsed-groups]`
  ancestor that must live OUTSIDE any LiveView stream (stream rows don't
  re-render on assign changes) — see the colocated <style> block in
  HttpExchangeComponents.http_exchange_details/1. Without it, toggling is
  client-side (JS.toggle) and resets when the row is re-rendered from scratch.
  The client-side toggle's operations are sticky, so a patch of the section
  keeps it as it was left; with `remember` the state also outlives the
  page: the `RememberCollapse` hook stores it per browser under that key
  and collapses the section again when it is drawn. With `collapsed` the
  client-side section is drawn collapsed and its first click opens it.
  """
  attr :title, :string, required: true
  attr :id, :string, required: true

  attr :toggle_event, :string, default: nil
  attr :toggle_target, :any, default: nil
  attr :group, :string, default: nil, doc: "Group key sent as phx-value-group."

  attr :remember, :string,
    default: nil,
    doc:
      "Client mode only: the key the collapsed state is remembered under in the browser (the RememberCollapse hook)."

  attr :collapsed, :boolean,
    default: false,
    doc: """
    Client mode only: draw the section collapsed (hidden content, turned
    chevron, "Expand" naming). The toggle is then built for that start, so
    its first click opens the section. Server mode takes its state from the
    `[data-collapsed-groups]` ancestor and ignores this.
    """

  attr :class, :string, default: "mt-6", doc: "The section's own spacing."

  slot :inner_block, required: true
  slot :aside, doc: "Beside the title, shown collapsed too (a status badge)."

  def details_subsection(assigns) do
    client? = is_nil(assigns.toggle_event)

    assigns =
      assigns
      |> assign(:remember, client? && assigns.remember)
      |> assign(:collapsed, client? && assigns.collapsed)

    ~H"""
    <div class={@class}>
      <h3 class="flex items-center gap-2 font-semibold text-gray-900 dark:text-white">
        <button
          type="button"
          id={(@toggle_event || @remember) && "#{@id}-toggle"}
          phx-click={
            if(@collapsed,
              do: collapsed_subsection_toggle_js("#{@id}-content", "#{@id}-chevron", @title),
              else:
                section_toggle_js(
                  @toggle_event,
                  "#{@id}-content",
                  "#{@id}-chevron",
                  @group,
                  @title
                )
            )
          }
          phx-target={@toggle_target}
          phx-value-group={@group}
          phx-hook={(@toggle_event && "CollapseLabel") || (@remember && "RememberCollapse")}
          data-remember={@remember}
          aria-expanded={if(@collapsed, do: "false", else: section_aria_expanded(@toggle_event))}
          aria-controls={@remember && "#{@id}-content"}
          aria-label={subsection_static_label(@toggle_event, @collapsed, @title)}
          title={subsection_static_label(@toggle_event, @collapsed, @title)}
          data-details-group-toggle={@toggle_event && @group}
          data-collapse-label={"Collapse #{@title}"}
          data-expand-label={"Expand #{@title}"}
          class="inline-flex items-center gap-1.5 cursor-pointer rounded p-1 -m-1 hover:bg-gray-50 dark:hover:bg-gray-700 transition-colors"
          data-no-expand="true"
        >
          <%!-- Written out rather than <.icon>, which builds
               class={[@name, @class]} at runtime. Subsections render in
               http_exchange_details/1 and pipeline_execution_details/1,
               inside expanded stream rows (the monitor's HTTP tab, Search
               results, the Executions tab), where change tracking is
               off, so that identical string was re-sent for every group of
               every expand. As a literal it is a template static. See the
               icon carve-out in CLAUDE.md. A collapsed start turns it with a
               style rather than the -rotate-90 class, which would make the
               class a dynamic; collapsed_subsection_toggle_js/3 flips that
               style. --%>
          <span
            id={"#{@id}-chevron"}
            data-details-group-chevron={@toggle_event && @group}
            {collapsed_style(@collapsed, "rotate: -90deg")}
            class="hero-chevron-down delayed-spin w-4 h-4 text-gray-500 dark:text-gray-300 transition-transform duration-150"
          />
          {@title}
        </button>
        {render_slot(@aside)}
      </h3>
      <div
        id={"#{@id}-content"}
        data-details-group-content={@toggle_event && @group}
        {collapsed_style(@collapsed, "display: none")}
        class="mt-3 space-y-3"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  # Client mode, drawn collapsed: JS.toggle shows the hidden content, the
  # chevron's turning style flips between turned and upright, and the
  # aria-expanded and naming toggles, which set their first value when the
  # current one differs, flip from the collapsed start to expanded.
  defp collapsed_subsection_toggle_js(content_id, chevron_id, label) do
    JS.toggle(to: "##{content_id}")
    |> JS.toggle_attribute({"style", "rotate: -90deg", "rotate: 0deg"}, to: "##{chevron_id}")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"})
    |> toggle_collapse_naming(label, nil)
  end

  # A spread rather than style={...}: HEEx renders a `style` attribute even
  # for false (`style=""`), and the open sections, every one in the table's
  # rows, should carry none.
  defp collapsed_style(true = _collapsed, style), do: [style: style]
  defp collapsed_style(_collapsed, _style), do: []

  defp subsection_static_label(nil = _toggle_event, true = _collapsed, label),
    do: "Expand #{label}"

  defp subsection_static_label(toggle_event, _collapsed, label),
    do: section_static_label(toggle_event, label)

  @doc """
  Renders a label-value pair with optional copy and filter buttons.

  ## Attributes

    * `label` - Field label (required)
    * `value` - Field value (optional if using inner_block)
    * `id` - DOM ID for the copy button
    * `copy` - Show copy button (default: false)
    * `copy_value` - Value to copy (defaults to `value`)
    * `monospace` - Use monospace font for value (default: false)
    * `break_all` - Allow breaking at any character (default: false)
    * `filter_field` - Field name for filter buttons
    * `filter_key` - Key for header/query param filters
    * `filter_event` - Event name for filter (default: "add_filter")
    * `show_filter_buttons` - Show filter buttons (default: true)
    * `target` - phx-target for filter events

  ## Slots

    * `inner_block` - Custom value content (badges, etc.)

  ## Examples

  ```heex
  <.details_field
    label="Exchange ID"
    value={@exchange.id}
    id={"copy-id-\#{@exchange.id}"}
    copy
    monospace
  />

  <.details_field label="Method" filter_field="method">
    <.method_badge method={@method} />
  </.details_field>
  ```
  """
  attr :label, :string, required: true
  attr :value, :string, default: nil
  attr :id, :string, default: nil
  attr :copy, :boolean, default: false
  attr :copy_value, :string, default: nil
  attr :monospace, :boolean, default: false
  attr :break_all, :boolean, default: false
  attr :filter_field, :string, default: nil
  attr :filter_key, :string, default: nil
  attr :filter_event, :string, default: "add_filter"
  attr :show_filter_buttons, :boolean, default: true
  attr :target, :any, default: nil

  attr :peek_ref, :string,
    default: nil,
    doc: "The ref of a masked value, for a peek button beside it (`peek_target`, `peek_shown`)."

  attr :peek_target, :any, default: nil
  attr :peek_shown, :boolean, default: false

  slot :inner_block

  def details_field(assigns) do
    # Use copy_value if provided, otherwise use value
    effective_copy_value = assigns.copy_value || assigns.value
    assigns = assign(assigns, :effective_copy_value, effective_copy_value)

    ~H"""
    <div>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
      <div class="mt-1 flex items-center gap-2">
        <%= if @inner_block != [] do %>
          {render_slot(@inner_block)}
        <% else %>
          <p
            data-peek-value={@peek_ref}
            phx-no-format
            class={[
              "text-sm text-gray-600 dark:text-gray-300",
              @monospace && "font-mono",
              @break_all && "break-all"
            ]}
          >{@value}</p>
        <% end %>
        <div
          :if={@copy || @peek_ref || (@filter_field && @show_filter_buttons)}
          class="flex items-center gap-1 flex-shrink-0"
        >
          <MaskedValue.peek_button
            :if={@peek_ref}
            id={@id && "peek-#{@id}"}
            ref={@peek_ref}
            shown={@peek_shown}
            target={@peek_target}
          />
          <.filter_buttons
            :if={@filter_field && @show_filter_buttons && @value}
            field={@filter_field}
            key={@filter_key}
            value={@value}
            event={@filter_event}
          />
          <.copy_button
            :if={@copy && @id && @effective_copy_value}
            id={@id}
            text={@effective_copy_value}
            title={"Copy #{@label} to clipboard"}
          />
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders a scrollable key-value list with copy-all button.

  Supports multi-value arrays (like duplicate headers).

  ## Attributes

    * `items` - Map of key-value pairs (required)
    * `id` - DOM ID prefix (required)
    * `label` - Section label
    * `max_height` - Max height CSS class (default: "max-h-48")
    * `filter_field` - Field name for filter buttons
    * `show_filter_buttons` - Show filter buttons (default: true)
    * `filter_event` - Event name for filter (default: "add_filter")
    * `target` - phx-target for filter events
    * `copy_pair_sep` / `copy_line_sep` - How the copy button joins the pairs.
      The text is rebuilt from the rendered rows rather than carried in an
      attribute, so the list is never sent twice.

  ## Examples

  ```heex
  <.details_kv_list
    items={@headers}
    id={"headers-\#{@exchange.id}"}
    label="Headers"
    filter_field="headers"
  />
  ```
  """
  attr :items, :map, required: true
  attr :id, :string, required: true
  attr :label, :string, default: nil
  # Accessible name for the scroll region when several lists share a visible
  # label on one page ("Headers" under both Request and Response).
  attr :region_label, :string, default: nil
  attr :max_height, :string, default: "max-h-48"
  attr :filter_field, :string, default: nil
  attr :show_filter_buttons, :boolean, default: true
  attr :filter_event, :string, default: "add_filter"
  attr :target, :any, default: nil

  attr :copy_pair_sep, :string,
    default: ": ",
    doc: "Between key and value in the copied text. Headers use \": \", query params \"=\"."

  attr :copy_line_sep, :string,
    default: "\n",
    doc: "Between pairs in the copied text. Headers use a newline, query params \"&\"."

  # The default grey is a template static and the function only returns an
  # override, nil for an ordinary value. It used to return the grey itself, and
  # inside a stream row that 33-byte string was re-sent for every header of
  # every expand.
  attr :value_class_fn, :any,
    default: nil,
    doc: """
    Function that takes a value and returns CSS classes layered over the default
    grey (e.g. for masked values), or nil. The classes must win over
    `text-gray-600 dark:text-gray-300`, so give them the `!` modifier.
    """

  attr :peek, :map,
    default: nil,
    doc: """
    `t:AlterneraProxyWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values: each masked value gets a peek button. nil renders
    the list as it always was.
    """

  attr :peek_ref, :string,
    default: nil,
    doc: "The ref of the list (`MaskedValue.peek_ref/4`); a value's ref is it and the key."

  attr :collapsible, :boolean,
    default: false,
    doc: """
    The label is a `<.section_toggle>` and the list `data-fold-body`, for a
    section something else folds (the `ReplayLayout` hook).
    """

  attr :fold, :atom,
    default: nil,
    values: [nil, :open, :closed],
    doc: "The label folds the list itself (`fold_js/1`, no hook), drawn open or closed."

  attr :fold_class, :any,
    default: "text-sm font-medium text-gray-700 dark:text-gray-300",
    doc: "The fold toggle's title look, for a smaller panel."

  def details_kv_list(assigns) do
    ~H"""
    <style :type={AlterneraProxyWeb.ColocatedCSS} phx-no-format>/* The key is displayed with a trailing colon but must not carry one in the
       DOM: CopyContent reads the key's textContent to rebuild the clipboard
       text, and query params join with "=" rather than ": ". A pseudo-element
       keeps the colon visual only, and costs nothing per row. */
    @layer components {
      [data-kv-key]::after {
        content: ":";
      }
    }</style>
    <div
      :if={@items && map_size(@items) > 0}
      data-kv-list
      data-copy-pair-sep={@copy_pair_sep}
      data-copy-line-sep={@copy_line_sep}
    >
      <div class="flex items-center justify-between">
        <.section_toggle :if={@collapsible and !@fold} title={@label} />
        <.section_toggle
          :if={@fold}
          title={@label}
          open={@fold == :open}
          class={@fold_class}
          id={"#{@id}-fold-toggle"}
          click={fold_js("#{@id}-fold")}
        />
        <span
          :if={@label && !@collapsible && !@fold}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          {@label}:
        </span>
        <%!-- No text= here on purpose. Passing the formatted list would duplicate
             every key and value into an attribute, on top of the copy of them
             already rendered below. Headers and query params reach several
             kilobytes (p90 ~4 KB of request headers alone, query params up to
             ~8 KB), and inside a stream the whole lot is re-sent on every
             expand. CopyContent rebuilds the text from the rendered rows. --%>
        <.copy_button
          id={"copy-all-#{@id}"}
          copy_kv={true}
          title={"Copy all #{@label || "items"} to clipboard"}
        />
      </div>
      <%!-- A focusable scroll pane needs a role and a name, or it is announced
           as an unlabelled blank stop with no hint of what it holds. --%>
      <div
        tabindex="0"
        role="region"
        aria-label={@region_label || @label || "Details"}
        data-fold-body={@collapsible}
        id={@fold && "#{@id}-fold"}
        class={[
          "mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 overflow-y-auto",
          @max_height,
          @fold == :closed && "hidden"
        ]}
      >
        <dl class="text-xs space-y-1">
          <.kv_item
            :for={{key, value} <- @items}
            key={key}
            value={value}
            filter_field={@filter_field}
            show_filter_buttons={@show_filter_buttons}
            filter_event={@filter_event}
            target={@target}
            value_class_fn={@value_class_fn}
            peek={@peek_ref && @peek}
            peek_ref={@peek_ref}
          />
        </dl>
      </div>
    </div>
    """
  end

  # Private component for rendering individual key-value items
  attr :key, :string, required: true
  attr :value, :any, required: true
  attr :filter_field, :string, default: nil
  attr :show_filter_buttons, :boolean, default: true
  attr :filter_event, :string, default: "add_filter"
  attr :target, :any, default: nil
  attr :value_class_fn, :any, default: nil
  attr :peek, :map, default: nil
  attr :peek_ref, :string, default: nil

  # A masked value a permitted viewer may look at: the token and an eye, or
  # the stored value and an eye-slash once it was asked for. Everything else,
  # and every row for a viewer without the permission, is the plain row.
  defp kv_item(%{peek: %{} = peek, value: value} = assigns) do
    if MaskedValue.token?(value) do
      ref = assigns.peek_ref <> ":" <> to_string(assigns.key)

      shown =
        case MaskedValue.peeked(peek, ref) do
          {:ok, stored} -> MaskedValue.display_text(stored)
          :error -> nil
        end

      assigns
      |> assign(:ref, ref)
      |> assign(:shown, shown)
      |> assign(:masked_class, assigns.value_class_fn && assigns.value_class_fn.(value))
      |> peekable_kv_row()
    else
      kv_row(assigns)
    end
  end

  defp kv_item(assigns), do: kv_row(assigns)

  # One row whatever the stored value is (several values of a repeated
  # header are joined), so that the page can change the value in place:
  # `data-peek-value` names the cell for the `peek_value` event, and
  # `data-masked-class` the classes it wears while it shows the token. The
  # filter buttons carry the token either way.
  defp peekable_kv_row(assigns) do
    ~H"""
    <div class="flex items-start gap-2">
      <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2" data-kv-key phx-no-format>{@key}</dt>
      <dd
        data-kv-value
        data-peek-value={@ref}
        data-masked-class={@masked_class}
        phx-no-format
        class={[
          "break-all flex-1 text-gray-600 dark:text-gray-300",
          is_nil(@shown) && @masked_class
        ]}
      >{@shown || @value}</dd>
      <%!-- A row of a <dl> may hold only <dt> and <dd>, so the controls
           are in a <dd> of their own, which carries no data-kv-value: the
           copied text is the key and value alone. --%>
      <dd :if={@filter_field && @show_filter_buttons} class="flex items-center gap-1 flex-shrink-0">
        <.filter_buttons field={@filter_field} key={@key} value={@value} event={@filter_event} />
      </dd>
      <dd class="flex-shrink-0">
        <MaskedValue.peek_button ref={@ref} shown={not is_nil(@shown)} target={@peek.target} />
      </dd>
    </div>
    """
  end

  defp kv_row(assigns) do
    ~H"""
    <%= if is_list(@value) do %>
      <%!-- Handle multi-value (like duplicate headers) --%>
      <div :for={single_value <- @value} class="flex items-start gap-2">
        <%!-- The key and value sit tight against their tags, and phx-no-format is
             what keeps them there: CopyContent rebuilds the clipboard text from
             these nodes and must not trim, or it would eat whitespace that is
             part of a value. Any newline or indentation inside the tag lands in
             textContent. Without phx-no-format the formatter reflows the tag and
             silently reintroduces it — kv_list_copy_test.exs fails if it does. --%>
        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2" data-kv-key phx-no-format>{@key}</dt>
        <dd
          data-kv-value
          phx-no-format
          class={[
            "break-all flex-1 text-gray-600 dark:text-gray-300",
            @value_class_fn && @value_class_fn.(single_value)
          ]}
        >{single_value}</dd>
        <dd :if={@filter_field && @show_filter_buttons} class="flex items-center gap-1 flex-shrink-0">
          <.filter_buttons
            field={@filter_field}
            key={@key}
            value={single_value}
            event={@filter_event}
          />
        </dd>
      </div>
    <% else %>
      <%!-- Handle single value --%>
      <div class="flex items-start gap-2">
        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2" data-kv-key phx-no-format>{@key}</dt>
        <dd
          data-kv-value
          phx-no-format
          class={[
            "break-all flex-1 text-gray-600 dark:text-gray-300",
            @value_class_fn && @value_class_fn.(@value)
          ]}
        >{@value}</dd>
        <dd :if={@filter_field && @show_filter_buttons} class="flex items-center gap-1 flex-shrink-0">
          <.filter_buttons field={@filter_field} key={@key} value={@value} event={@filter_event} />
        </dd>
      </div>
    <% end %>
    """
  end

  @doc """
  Renders a loading state with centered spinner and message.

  ## Attributes

    * `message` - Loading message (default: "Loading details...")
    * `class` - Additional CSS classes

  ## Examples

      <.details_loading :if={!@has_full_details} />

      <.details_loading message="Fetching response body..." />
  """
  attr :message, :string, default: "Loading details..."
  attr :class, :string, default: nil

  def details_loading(assigns) do
    ~H"""
    <div class={["flex items-center justify-center py-8", @class]}>
      <div class="text-center">
        <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-600 dark:border-blue-400 mx-auto mb-2">
        </div>
        <p class="text-sm text-gray-500 dark:text-gray-300">
          {@message}
        </p>
      </div>
    </div>
    """
  end

  @doc """
  Renders a labeled code/preformatted block with copy button.

  ## Attributes

    * `label` - Block label (required)
    * `value` - Text content (required)
    * `id` - DOM ID for copy button (required)
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.details_code_block
    label="Error Message"
    value={@error.message}
    id={"error-msg-\#{@error.id}"}
  />
  ```
  """
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :id, :string, required: true
  attr :class, :string, default: nil

  def details_code_block(assigns) do
    ~H"""
    <div class={@class}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
      <div class="mt-1 flex items-start gap-2">
        <div class="flex-1 text-sm text-gray-900 dark:text-gray-100 font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded break-all">
          {@value}
        </div>
        <.copy_button id={@id} text={@value} title={"Copy #{@label}"} />
      </div>
    </div>
    """
  end

  @doc """
  Renders a labeled content block with optional header info and copy button.

  Use this for content that needs a container with a header row.

  ## Attributes

    * `label` - Block label (required)
    * `id` - DOM ID for the container (required for copy functionality)
    * `info` - Optional info text shown after label (e.g., size)
    * `copy` - Show copy button (default: false)
    * `copy_text` - Text to copy (if not using container_id)
    * `warning` - Optional warning message shown inside container
    * `class` - Additional CSS classes

  ## Slots

    * `inner_block` - Block content (required)
    * `controls` - Optional controls shown before content

  ## Examples

  ```heex
  <.details_block label="Payload" id="payload-123" info="1.2 KB" copy>
    <:controls>
      <button>Prettify</button>
    </:controls>
    <pre>{@payload}</pre>
  </.details_block>
  ```
  """
  attr :label, :string, required: true
  attr :id, :string, required: true
  attr :info, :string, default: nil
  attr :copy, :boolean, default: false
  attr :copy_text, :string, default: nil
  attr :warning, :string, default: nil
  attr :class, :string, default: nil

  slot :inner_block, required: true
  slot :controls

  def details_block(assigns) do
    ~H"""
    <div class={@class}>
      <div class="flex items-start justify-between mb-2">
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
          {@label}<span :if={@info}>: {@info}</span>
        </span>
        <.copy_button
          :if={@copy}
          id={"#{@id}-copy"}
          text={@copy_text}
          container_id={if(@copy_text, do: nil, else: @id)}
          title={"Copy #{@label}"}
        />
      </div>
      <div
        id={@id}
        class="bg-white dark:bg-gray-800 rounded border border-gray-200 dark:border-gray-600 p-3"
      >
        <div :if={@warning} class="mb-2 text-xs text-amber-600 dark:text-amber-400">
          {@warning}
        </div>
        <div :if={@controls != []}>
          {render_slot(@controls)}
        </div>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Renders a body display with BodyDisplay hook for JSON/XML/HTML formatting.

  ## Attributes

    * `id` - DOM ID for the pre element (required)
    * `content` - Formatted content to display (required)
    * `record_id` - ID of the record (for hook events)
    * `record_type` - Type of record: "http_exchange", "websocket_message", etc.
    * `is_json` - Whether content is JSON
    * `is_xml` - Whether content is XML
    * `is_html` - Whether content is HTML
    * `is_prettified` - Whether content is already prettified
    * `has_nested` - Whether JSON has nested JSON strings
    * `target` - phx-target for events
    * `max_height` - Max height CSS (default: "max-h-[70vh]")
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.details_body_display
    id={"payload-\#{@id}"}
    content={@formatted_payload}
    record_id={@id}
    record_type="websocket_message"
    is_json={true}
    target={@target}
  />
  ```
  """
  attr :id, :string, required: true
  attr :content, :string, required: true
  attr :record_id, :string, default: nil
  attr :record_type, :string, default: nil
  attr :is_json, :boolean, default: false
  attr :is_xml, :boolean, default: false
  attr :is_html, :boolean, default: false
  attr :is_prettified, :boolean, default: false
  attr :has_nested, :boolean, default: false
  attr :target, :any, default: nil
  attr :max_height, :string, default: "max-h-[70vh]"
  attr :class, :string, default: nil

  attr :label, :string,
    default: "Body content",
    doc: "accessible name for the scrollable pane"

  def details_body_display(assigns) do
    ~H"""
    <pre
      id={@id}
      tabindex="0"
      role="region"
      aria-label={@label}
      phx-hook="BodyDisplay"
      data-is-prettified={to_string(@is_prettified)}
      data-has-nested={to_string(@has_nested)}
      data-is-json={to_string(@is_json)}
      data-is-xml={to_string(@is_xml)}
      data-is-html={to_string(@is_html)}
      data-record-id={@record_id}
      data-record-type={@record_type}
      data-target={@target}
      class={[
        "text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono overflow-y-auto",
        @max_height,
        @class
      ]}
    ><%= @content %></pre>
    """
  end

  @doc """
  Renders Prettify/Raw/Expand controls for body content.

  Use this with `details_body_display` for JSON/XML/HTML content.

  ## Attributes

    * `body_id` - DOM ID of the body element (required)
    * `record_id` - ID of the record (required)
    * `record_type` - Type: "http_exchange", "websocket_message", etc. (required)
    * `is_json` - Whether content is JSON
    * `is_xml` - Whether content is XML
    * `is_html` - Whether content is HTML
    * `is_prettified` - Whether content is already prettified
    * `has_nested` - Whether JSON has nested JSON strings
    * `target` - phx-target for events
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.details_body_controls
    body_id={"payload-\#{@id}"}
    record_id={@id}
    record_type="websocket_message"
    is_json={true}
    is_prettified={true}
    has_nested={true}
    target={@target}
  />
  ```
  """
  attr :body_id, :string, required: true
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :is_json, :boolean, default: false
  attr :is_xml, :boolean, default: false
  attr :is_html, :boolean, default: false
  attr :is_prettified, :boolean, default: false
  attr :has_nested, :boolean, default: false
  attr :target, :any, default: nil
  attr :class, :string, default: nil

  def details_body_controls(assigns) do
    show_controls = assigns.is_json || assigns.is_xml || assigns.is_html
    assigns = assign(assigns, :show_controls, show_controls)

    ~H"""
    <div :if={@show_controls} class={["mb-2 flex gap-2", @class]}>
      <button
        :if={!@is_prettified}
        type="button"
        phx-click="prettify_body"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@record_id}
        phx-value-record-type={@record_type}
        data-no-expand="true"
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        title="Prettify content"
      >
        <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Prettify
      </button>

      <button
        :if={@is_prettified}
        type="button"
        phx-click="show_raw_body"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@record_id}
        phx-value-record-type={@record_type}
        data-no-expand="true"
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        title="Show raw content"
      >
        <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Raw
      </button>

      <button
        :if={@is_json && @has_nested && @is_prettified}
        id={"expand-button-#{@body_id}"}
        type="button"
        phx-click="expand_nested_json"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@record_id}
        phx-value-record-type={@record_type}
        data-no-expand="true"
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        title="Expand nested JSON strings"
      >
        <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" /> Expand nested
      </button>
    </div>
    """
  end

  @doc """
  Renders an empty state message for when no content is available.

  ## Attributes

    * `message` - Message to display (required)
    * `icon` - Hero icon name (default: "hero-document")
    * `class` - Additional CSS classes

  ## Examples

      <.details_empty message="No headers available" />

      <.details_empty message="Response not received" icon="hero-clock" />
  """
  attr :message, :string, required: true
  attr :icon, :string, default: "hero-document"
  attr :class, :string, default: nil
  attr :id, :string, default: nil

  def details_empty(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        "flex flex-col items-center justify-center py-4 text-gray-600 dark:text-gray-300",
        @class
      ]}
    >
      <.icon name={@icon} class="w-8 h-8 mb-2" />
      <p class="text-sm">{@message}</p>
    </div>
    """
  end

  @doc """
  Renders a badge-style value display for status codes, methods, etc.

  ## Attributes

    * `value` - Value to display (required)
    * `color` - Badge color: "green", "yellow", "red", "blue", "gray" (default: "gray")
    * `class` - Additional CSS classes

  ## Examples

      <.details_badge value="200" color="green" />
      <.details_badge value="GET" color="blue" />
  """
  attr :value, :string, required: true
  attr :color, :string, default: "gray"
  attr :class, :string, default: nil

  def details_badge(assigns) do
    assigns =
      assign(assigns, :color_class, "alternera-pill-#{details_badge_color(assigns.color)}")

    ~H"""
    <span class={["alternera-pill", @color_class, @class]}>
      {@value}
    </span>
    """
  end

  defp details_badge_color(color)
       when color in ~w(green yellow red blue purple orange),
       do: color

  defp details_badge_color(_other), do: "gray"

  @doc """
  Renders a collapsible section that can be expanded/collapsed.

  ## Attributes

    * `title` - Section title (required)
    * `id` - DOM ID (required for toggle functionality)
    * `expanded` - Whether initially expanded (default: false)
    * `copy_text` - Text to copy (adds a copy button to header)
    * `class` - Additional CSS classes

  ## Slots

    * `inner_block` - Collapsible content (required)

  ## Examples

  ```heex
  <.details_collapsible title="Raw Headers" id="raw-headers-123">
    <pre>{@raw_headers}</pre>
  </.details_collapsible>

  <.details_collapsible
    title="Certificate PEM"
    id="cert-pem-123"
    copy_text={@certificate_pem}
  >
    <pre>{@certificate_pem}</pre>
  </.details_collapsible>
  ```
  """
  attr :title, :string, required: true
  attr :id, :string, required: true
  attr :expanded, :boolean, default: false
  attr :copy_text, :string, default: nil
  attr :class, :string, default: nil

  slot :inner_block, required: true
  slot :subtitle

  def details_collapsible(assigns) do
    ~H"""
    <div id={@id} class={["border border-gray-200 dark:border-gray-700 rounded", @class]}>
      <div class="flex items-center justify-between p-3 hover:bg-gray-50 dark:hover:bg-gray-800">
        <button
          type="button"
          phx-click={
            Phoenix.LiveView.JS.toggle(to: "##{@id}-content")
            |> Phoenix.LiveView.JS.toggle_class("rotate-180", to: "##{@id}-chevron")
          }
          class="flex-1 flex items-center justify-between text-left text-sm font-medium text-gray-700 dark:text-gray-300 cursor-pointer"
          data-no-expand="true"
        >
          <span>{@title}</span>
          <div class="flex items-center gap-3">
            {render_slot(@subtitle)}
            <.icon
              id={"#{@id}-chevron"}
              name="hero-chevron-down"
              class={[
                "w-4 h-4 transition-transform duration-150",
                @expanded && "rotate-180"
              ]}
            />
          </div>
        </button>
        <.copy_button
          :if={@copy_text}
          id={"#{@id}-copy"}
          text={@copy_text}
          title="Copy to clipboard"
          class="ml-2"
        />
      </div>
      <div
        id={"#{@id}-content"}
        class={["p-3 border-t border-gray-200 dark:border-gray-700", if(!@expanded, do: "hidden")]}
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  # ==========================================================================
  # Body Display Components
  # ==========================================================================

  @doc """
  Main orchestrator for body content display.

  Handles text, binary, empty, and error states with appropriate rendering.
  Uses DataMasker to get displayable content and routes to sub-components.

  Includes optional header with label, decompressed indicator, and copy button.

  ## Attributes

    * `record` - The record containing body data (required)
    * `tenant_id` - Tenant ID for masking configuration
    * `masking_scope` - What the body is masked under when it is not the
      tenant (`AlterneraProxy.DataMasker.scope/0`). Defaults to `tenant_id`
    * `peek` / `peek_ref` - For a viewer who may look at masked values
      (`AlterneraProxyWeb.Components.MaskedValue.peek/0`) and the ref of this
      body: a body with masked parts gets one peek button in its header,
      which swaps the masked body for the stored one and back
    * `body_type` - Explicit body type: "probe", "response", or nil for auto-detect
    * `target` - phx-target for events
    * `id` - Container ID for copy functionality (required if show_copy is true)
    * `label` - Label text (default: "Body")
    * `show_label` - Whether to show the header row (default: true)
    * `show_copy` - Whether to show copy button (default: true)
    * `fill_height` - Grow to fill the parent's remaining vertical space
      instead of capping the text body at `max-h-96`. Requires every
      ancestor up to the height-constrained container to be a
      `flex flex-col min-h-0` chain (text bodies only; binary/empty
      states keep their natural height)
    * `body_id` - DOM id of the body pane. Defaults to
      `body-<type>-<record id>`; a second pane of the same record on the
      page (the body after the pipelines) needs its own
    * `format_controls` - Whether a text body gets the Prettify / Raw /
      Expand nested buttons (default: true). Those re-read the body from the
      database by record id, so a pane showing anything else (the body after
      the pipelines), or one on a page that does not handle those events, turns
      them off
    * `download_target` - phx-target of the Download buttons of a file-stored
      or binary body (`download_body`). Nil sends them to the LiveView, which
      the monitor and the search page handle; a component that renders a body
      on another page (`AlterneraProxyWeb.Components.CallResponse`) handles
      them itself

  ## Examples

      <.body_display
        record={@exchange}
        tenant_id={@tenant_id}
        body_type="response"
        id="response-body-123"
        target={@myself}
      />

      <!-- Without header -->
      <.body_display
        record={@exchange}
        body_type="probe"
        show_label={false}
      />
  """
  attr :record, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :masking_scope, :any, default: nil
  attr :peek, :map, default: nil
  attr :peek_ref, :string, default: nil
  attr :body_type, :string, default: nil
  attr :target, :any, default: nil
  attr :id, :string, default: nil
  attr :label, :string, default: "Body"
  attr :show_label, :boolean, default: true
  attr :show_copy, :boolean, default: true
  attr :fill_height, :boolean, default: false
  attr :body_id, :string, default: nil
  attr :format_controls, :boolean, default: true
  attr :download_target, :any, default: nil

  attr :collapsible, :boolean,
    default: false,
    doc: """
    The label is a `<.section_toggle>` and what is under it `data-fold-body`,
    for a section something else folds (the `ReplayLayout` hook).
    """

  attr :fold, :atom,
    default: nil,
    values: [nil, :open, :closed],
    doc: "The label folds the body itself (`fold_js/1`, no hook), drawn open or closed."

  attr :fold_class, :any,
    default: "text-sm font-medium text-gray-700 dark:text-gray-300",
    doc: "The fold toggle's title look, for a smaller panel."

  def body_display(assigns) do
    record_type = determine_body_record_type(assigns.record, assigns[:body_type])

    actual_body_type =
      determine_body_actual_type(assigns.record, assigns[:body_type], record_type)

    body_id = assigns.body_id || "body-#{actual_body_type}-#{assigns.record.id}"

    # Check for decompressed flag based on body type
    decompressed_field =
      case actual_body_type do
        "probe" -> :request_body_decompressed
        "response" -> :response_body_decompressed
        _ -> :body_decompressed
      end

    is_decompressed = Map.get(assigns.record, decompressed_field, false) == true

    # Generate container id if not provided
    container_id = assigns.id || "body-container-#{actual_body_type}-#{assigns.record.id}"

    assigns =
      assigns
      |> assign(:record_type, record_type)
      |> assign(:body_id, body_id)
      |> assign(:actual_body_type, actual_body_type)
      |> assign(:is_decompressed, is_decompressed)
      |> assign(:container_id, container_id)

    {datamasker_result, peek_state} = displayable_body(assigns, actual_body_type)

    assigns
    |> assign(:peek_state, peek_state)
    |> render_body_content(datamasker_result)
  end

  # `{result, peek_state}`: `:none` (no button: nothing is masked, or the
  # viewer may not look), `:masked` (the eye) or `:shown` (the stored body,
  # taken from what the page holds for this ref, and the eye-slash).
  defp displayable_body(%{peek: %{} = peek, peek_ref: ref} = assigns, body_type)
       when is_binary(ref) do
    case MaskedValue.peeked(peek, ref) do
      {:ok, stored} when is_binary(stored) ->
        {{:ok, :text, stored}, :shown}

      _not_peeked ->
        {result, masked?} =
          DataMasker.get_displayable_body_content_flagged(
            assigns.record,
            assigns[:masking_scope] || assigns[:tenant_id],
            body_type
          )

        {result, if(masked?, do: :masked, else: :none)}
    end
  end

  defp displayable_body(assigns, body_type) do
    result =
      DataMasker.get_displayable_body_content(
        assigns.record,
        assigns[:masking_scope] || assigns[:tenant_id],
        body_type
      )

    {result, :none}
  end

  # Render text content
  defp render_body_content(assigns, {:ok, :text, content}) do
    body_type = assigns.actual_body_type
    content_type = Map.get(assigns.record, body_field_name(body_type, :content_type))
    {is_json, is_xml, is_html, has_nested} = analyze_text_content(content, content_type)
    {display_content, is_prettified} = prettify_text_content(content, is_json, is_xml, is_html)

    assigns =
      assigns
      |> assign(:content, display_content)
      |> assign(:is_json, is_json)
      |> assign(:is_xml, is_xml)
      |> assign(:is_html, is_html)
      |> assign(:has_nested, has_nested)
      |> assign(:is_prettified, is_prettified)
      |> assign(:record_id, to_string(assigns.record.id))
      |> assign(:storage_type, Map.get(assigns.record, body_field_name(body_type, :storage_type)))
      |> assign(:body_size, Map.get(assigns.record, body_field_name(body_type, :body_size)))
      |> assign(
        :is_truncated,
        Map.get(assigns.record, body_field_name(body_type, :is_truncated), false)
      )
      |> assign(
        :truncation_note,
        Map.get(assigns.record, body_field_name(body_type, :truncation_note))
      )
      |> assign(:content_type, content_type)

    ~H"""
    <div id={@container_id} class={@fill_height && "flex-1 min-h-0 flex flex-col"}>
      <.body_header
        :if={@show_label}
        label={@label}
        collapsible={@collapsible}
        fold={@fold}
        fold_class={@fold_class}
        is_decompressed={@is_decompressed}
        show_copy={@show_copy}
        container_id={@container_id}
        copy_button_id={"copy-#{@container_id}"}
        peek_state={@peek_state}
        peek_ref={@peek_ref}
        peek_target={@peek && @peek.target}
        find_target={@body_id}
      />

      <div
        data-fold-body={@collapsible}
        id={@fold && "#{@container_id}-fold"}
        class={[
          "mt-1",
          @fill_height && "flex-1 min-h-0 flex flex-col",
          @fold == :closed && "hidden"
        ]}
      >
        <.body_truncation_warning
          :if={@is_truncated}
          storage_type={@storage_type}
          body_size={@body_size}
          record_id={@record_id}
          record_type={@record_type}
          note={@truncation_note}
          download_target={@download_target}
        />

        <.body_text_display
          content={@content}
          body_id={@body_id}
          record_id={@record_id}
          record_type={@record_type}
          is_json={@is_json}
          is_xml={@is_xml}
          is_html={@is_html}
          has_nested={@has_nested}
          is_prettified={@is_prettified}
          target={@target}
          fill_height={@fill_height}
          format_controls={@format_controls}
        />

        <.body_file_info
          :if={@storage_type == :file}
          body_size={@body_size}
          content_type={@content_type}
          record_id={@record_id}
          record_type={@record_type}
          download_target={@download_target}
        />
      </div>
    </div>
    """
  end

  # Render binary content
  defp render_body_content(assigns, {:ok, :binary, hex_preview}) do
    body_type = assigns.actual_body_type
    content_type = Map.get(assigns.record, body_field_name(body_type, :content_type)) || "unknown"
    storage_type = Map.get(assigns.record, body_field_name(body_type, :storage_type))
    body_size = Map.get(assigns.record, body_field_name(body_type, :body_size), 0)

    assigns =
      assigns
      |> assign(:hex_preview, hex_preview)
      |> assign(:content_type, content_type)
      |> assign(:storage_type, storage_type)
      |> assign(:body_size, body_size)
      |> assign(:record_id, to_string(assigns.record.id))

    ~H"""
    <div id={@container_id}>
      <.body_header
        :if={@show_label}
        label={@label}
        collapsible={@collapsible}
        is_decompressed={@is_decompressed}
        show_copy={@show_copy}
        container_id={@container_id}
        copy_button_id={"copy-#{@container_id}"}
      />

      <div class="mt-1" data-fold-body={@collapsible}>
        <.body_binary_display
          hex_preview={@hex_preview}
          body_size={@body_size}
          content_type={@content_type}
          storage_type={@storage_type}
          record_id={@record_id}
          record_type={@record_type}
          body_id={@body_id}
          download_target={@download_target}
        />
      </div>
    </div>
    """
  end

  # Render empty body
  defp render_body_content(assigns, {:ok, :empty, _}) do
    ~H"""
    <div id={@container_id}>
      <.body_header
        :if={@show_label}
        label={@label}
        collapsible={@collapsible}
        is_decompressed={false}
        show_copy={false}
        container_id={@container_id}
        copy_button_id={"copy-#{@container_id}"}
      />
      <div class="mt-1 text-xs text-gray-500 dark:text-gray-300 italic" data-fold-body={@collapsible}>
        No body content
      </div>
    </div>
    """
  end

  # Render no body error
  defp render_body_content(assigns, {:error, :no_body}) do
    ~H"""
    <div id={@container_id}>
      <.body_header
        :if={@show_label}
        label={@label}
        collapsible={@collapsible}
        is_decompressed={false}
        show_copy={false}
        container_id={@container_id}
        copy_button_id={"copy-#{@container_id}"}
      />
      <div class="mt-1 bg-gray-50 dark:bg-gray-900 rounded p-3 text-xs" data-fold-body={@collapsible}>
        <span class="text-gray-500 dark:text-gray-300 italic">No body content</span>
      </div>
    </div>
    """
  end

  # Render other errors
  defp render_body_content(assigns, {:error, reason}) do
    assigns = assign(assigns, :error_reason, reason)

    ~H"""
    <div id={@container_id}>
      <.body_header
        :if={@show_label}
        label={@label}
        collapsible={@collapsible}
        is_decompressed={false}
        show_copy={false}
        container_id={@container_id}
        copy_button_id={"copy-#{@container_id}"}
      />
      <div class="mt-1 text-xs text-red-600 dark:text-red-400" data-fold-body={@collapsible}>
        <div class="font-semibold">Error loading body content</div>
        <div class="text-xs text-gray-500 dark:text-gray-300 mt-1">
          <%= cond do %>
            <% @error_reason == :display_error -> %>
              Internal display error. Check logs for details.
            <% @error_reason == :file_not_found -> %>
              Body file not found on disk.
            <% is_atom(@error_reason) -> %>
              Error: {Atom.to_string(@error_reason)}
            <% true -> %>
              Error: {inspect(@error_reason)}
          <% end %>
        </div>
        <div class="text-xs text-gray-400 mt-1">
          Record type: {Map.get(@record, :storage_type, "unknown")}
        </div>
      </div>
    </div>
    """
  end

  # Private component for body header with label, decompressed indicator, and copy button
  attr :label, :string, required: true
  attr :is_decompressed, :boolean, default: false
  attr :show_copy, :boolean, default: true
  attr :container_id, :string, required: true
  attr :copy_button_id, :string, required: true
  attr :peek_state, :atom, default: :none
  attr :peek_ref, :string, default: nil
  attr :peek_target, :any, default: nil
  attr :collapsible, :boolean, default: false
  attr :fold, :atom, default: nil
  attr :fold_class, :any, default: nil
  attr :find_target, :string, default: nil, doc: "A text body's pane, for the find box"

  defp body_header(assigns) do
    ~H"""
    <div class="flex items-start justify-between">
      <span class="inline-flex items-center text-sm font-medium text-gray-700 dark:text-gray-300">
        <.section_toggle :if={@collapsible and !@fold} title={@label} />
        <.section_toggle
          :if={@fold}
          title={@label}
          open={@fold == :open}
          class={@fold_class}
          id={"#{@container_id}-fold-toggle"}
          click={fold_js("#{@container_id}-fold")}
        />
        <span :if={!@collapsible and !@fold}>{@label}:</span>
        <span
          :if={@is_decompressed}
          class="ml-1 text-xs text-blue-600 dark:text-blue-400"
          title="Body was decompressed before storage"
        >
          🗜️ Decompressed
        </span>
      </span>
      <div class="flex items-center gap-1">
        <%!-- Marks every match in the body as shown (the EditorFind hook
          in its text mode); nothing goes to the server. --%>
        <EditorFind.editor_find
          :if={@find_target}
          id={"#{@find_target}-find"}
          target_id={@find_target}
          mode="text"
          placeholder="Find in body"
          input_class="w-44"
        />
        <MaskedValue.peek_button
          :if={@peek_state != :none}
          id={"peek-#{@container_id}"}
          ref={@peek_ref}
          shown={@peek_state == :shown}
          target={@peek_target}
        />
        <.copy_button
          :if={@show_copy}
          id={@copy_button_id}
          container_id={@container_id}
          title="Copy body to clipboard"
        />
      </div>
    </div>
    """
  end

  @doc """
  The `JS` a `fold` toggle runs: shows or hides `id`, and keeps its
  button's (`<id>-toggle`) `aria-expanded` and chevron in step.
  """
  @spec fold_js(String.t()) :: JS.t()
  def fold_js(id) do
    JS.toggle_class("hidden", to: "##{id}")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{id}-toggle")
    |> JS.toggle_attribute({"data-open", "true"}, to: "##{id}-toggle .alternera-chevron")
  end

  @doc """
  Shows truncation warning with download button for large content.

  ## Attributes

    * `storage_type` - :file or :inline
    * `body_size` - Original body size in bytes
    * `record_id` - ID of the record for download
    * `record_type` - Type for download event
  """
  attr :storage_type, :atom, required: true
  attr :body_size, :integer, required: true
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :note, :string, default: nil, doc: "why it was cut, when not the domain's storage setting"
  attr :download_target, :any, default: nil, doc: "phx-target of the Download button"

  def body_truncation_warning(assigns) do
    ~H"""
    <.callout kind={:warning} size={:sm} icon={nil} class="mb-2">
      <%= if @storage_type == :file do %>
        📄 Large content stored as file - Total size: {FormatHelpers.format_bytes(@body_size)}
        <span class="ml-2">
          <button
            class="inline-flex items-center underline hover:no-underline"
            phx-click="download_body"
            phx-target={@download_target}
            phx-value-record-id={@record_id}
            phx-value-type={@record_type}
          >
            <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
            <span class="hidden sm:inline ml-1">
              Download full content
            </span>
          </button>
        </span>
      <% else %>
        ⚠️ Large content truncated to 64KB - Original size: {FormatHelpers.format_bytes(@body_size)}
        <span class="ml-2 text-xs">
          ({@note || "Domain not configured for file storage"})
        </span>
      <% end %>
    </.callout>
    """
  end

  @doc """
  Renders text body content with prettify/raw/expand controls.

  Uses the BodyDisplay JS hook for client-side interaction.

  ## Attributes

    * `content` - Formatted content to display
    * `body_id` - DOM ID for the pre element
    * `record_id` - ID of the record
    * `record_type` - Type for events
    * `is_json` - Whether content is JSON
    * `is_xml` - Whether content is XML
    * `is_html` - Whether content is HTML
    * `has_nested` - Whether JSON has nested JSON strings
    * `is_prettified` - Whether content is already prettified
    * `target` - phx-target for events
    * `format_controls` - Whether to show the Prettify / Raw / Expand nested
      buttons (default: true)
    * `fill_height` - Grow the pre to fill the parent flex column instead
      of capping at `max-h-96` (parent chain must be `flex flex-col min-h-0`)
  """
  attr :content, :string, required: true
  attr :body_id, :string, required: true
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :is_json, :boolean, default: false
  attr :is_xml, :boolean, default: false
  attr :is_html, :boolean, default: false
  attr :has_nested, :boolean, default: false
  attr :is_prettified, :boolean, default: false
  attr :target, :any, default: nil
  attr :fill_height, :boolean, default: false
  attr :format_controls, :boolean, default: true

  def body_text_display(assigns) do
    ~H"""
    <div class={["relative", @fill_height && "flex-1 min-h-0 flex flex-col"]}>
      <div :if={@format_controls} class="absolute top-2 right-2 z-10 flex gap-1">
        <button
          :if={(@is_json || @is_xml || @is_html) && !@is_prettified}
          type="button"
          phx-click="prettify_body"
          phx-target={@target}
          phx-value-body-id={@body_id}
          phx-value-record-id={@record_id}
          phx-value-record-type={@record_type}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          title={"Prettify #{content_type_label(@is_json, @is_xml, @is_html)}"}
        >
          <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Prettify
        </button>

        <button
          :if={(@is_json || @is_xml || @is_html) && @is_prettified}
          type="button"
          phx-click="show_raw_body"
          phx-target={@target}
          phx-value-body-id={@body_id}
          phx-value-record-id={@record_id}
          phx-value-record-type={@record_type}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          title={"Show raw #{content_type_label(@is_json, @is_xml, @is_html)}"}
        >
          <.icon name="hero-document-text" class="w-3 h-3 mr-1" /> Raw
        </button>

        <button
          :if={@has_nested && @is_json && @is_prettified}
          id={"expand-button-#{@body_id}"}
          type="button"
          phx-click="expand_nested_json"
          phx-target={@target}
          phx-value-body-id={@body_id}
          phx-value-record-id={@record_id}
          phx-value-record-type={@record_type}
          class="inline-flex items-center px-2 py-1 text-xs font-medium text-purple-700 bg-purple-50 hover:bg-purple-100 dark:bg-purple-900 dark:text-purple-300 dark:hover:bg-purple-800 border border-purple-300 dark:border-purple-600 rounded shadow-sm transition-colors duration-150"
          title="Expand nested JSON strings"
        >
          <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" /> Expand nested
        </button>
      </div>

      <pre
        id={@body_id}
        tabindex="0"
        role="region"
        aria-label="Body content"
        class={[
          "text-xs text-gray-600 dark:text-gray-300 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 overflow-auto whitespace-pre-wrap break-all",
          if(@fill_height, do: "flex-1 min-h-0", else: "max-h-96")
        ]}
        phx-hook="BodyDisplay"
        data-is-prettified={to_string(@is_prettified)}
        data-has-nested={to_string(@has_nested)}
        data-is-json={to_string(@is_json)}
        data-is-xml={to_string(@is_xml)}
        data-is-html={to_string(@is_html)}
        data-record-id={@record_id}
        data-record-type={@record_type}
        data-target={@target}
      ><%= @content %></pre>
    </div>
    """
  end

  @doc """
  Renders binary content with hex preview and download option.

  ## Attributes

    * `hex_preview` - Hex dump of first 1024 bytes
    * `body_size` - Total body size in bytes
    * `content_type` - MIME content type
    * `storage_type` - :file or :inline
    * `record_id` - ID of the record
    * `record_type` - Type for download event
    * `body_id` - DOM ID prefix
  """
  attr :hex_preview, :string, required: true
  attr :body_size, :integer, required: true
  attr :content_type, :string, required: true
  attr :storage_type, :atom, required: true
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :body_id, :string, required: true
  attr :download_target, :any, default: nil, doc: "phx-target of the Download button"

  def body_binary_display(assigns) do
    ~H"""
    <div class="binary-body-display">
      <.callout kind={:info} size={:sm} icon={nil} class="mb-2">
        📁 Binary content ({FormatHelpers.format_bytes(@body_size)}) - {@content_type}
        <span :if={@storage_type == :file} class="ml-2">
          <button
            class="inline-flex items-center underline hover:no-underline"
            phx-click="download_body"
            phx-target={@download_target}
            phx-value-record-id={@record_id}
            phx-value-type={@record_type}
          >
            <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
            <span class="hidden sm:inline ml-1">
              Download
            </span>
          </button>
        </span>
      </.callout>

      <div class="text-xs text-gray-500 dark:text-gray-300 mb-2">
        Hex preview (first 1024 bytes):
      </div>
      <pre
        id={"hex-preview-#{@body_id}"}
        tabindex="0"
        role="region"
        aria-label="Hex preview of the body"
        class="text-xs font-mono text-gray-600 dark:text-gray-300 bg-gray-900 dark:bg-gray-950 text-green-400 rounded p-3 max-h-64 overflow-auto"
      ><%= @hex_preview %></pre>
    </div>
    """
  end

  @doc """
  Shows file storage info with download button.

  ## Attributes

    * `body_size` - Body size in bytes
    * `content_type` - MIME content type
    * `record_id` - ID of the record
    * `record_type` - Type for download event
  """
  attr :body_size, :integer, required: true
  attr :content_type, :string, default: nil
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :download_target, :any, default: nil, doc: "phx-target of the Download button"

  def body_file_info(assigns) do
    ~H"""
    <div class="mt-2 flex items-center gap-2">
      <span class="text-xs text-gray-500 dark:text-gray-300">
        Stored as file: {FormatHelpers.format_bytes(@body_size)} | Type: {@content_type || "unknown"}
      </span>
      <button
        phx-click="download_body"
        phx-target={@download_target}
        phx-value-record-id={@record_id}
        phx-value-type={@record_type}
        class="alternera-btn alternera-btn-primary alternera-btn-xs"
      >
        <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
        <span class="hidden sm:inline ml-1">
          Download
        </span>
      </button>
    </div>
    """
  end

  # ==========================================================================
  # Body Display Helper Functions
  # ==========================================================================

  defp content_type_label(true, _, _), do: "JSON"
  defp content_type_label(_, true, _), do: "XML"
  defp content_type_label(_, _, true), do: "HTML"
  defp content_type_label(_, _, _), do: "content"

  # Determines record type from explicit body_type or struct/map inspection
  defp determine_body_record_type(_record, body_type) when is_binary(body_type), do: body_type

  defp determine_body_record_type(record, _body_type) when is_struct(record) do
    case record.__struct__ do
      AlterneraProxy.Proxy.ProxyRequest -> "probe"
      AlterneraProxy.Proxy.ProxyResponse -> "response"
      AlterneraProxy.Proxy.HttpExchange -> "unknown"
      _ -> "unknown"
    end
  end

  defp determine_body_record_type(record, _body_type) when is_map(record) do
    has_request =
      Map.has_key?(record, :request_text_body) or Map.has_key?(record, :request_binary_body)

    has_response =
      Map.has_key?(record, :response_text_body) or Map.has_key?(record, :response_binary_body)

    cond do
      has_request and not has_response -> "probe"
      has_response and not has_request -> "response"
      Map.has_key?(record, :text_body) -> "response"
      true -> "unknown"
    end
  end

  defp determine_body_record_type(_record, _body_type), do: "unknown"

  # Determines actual body type from explicit param, record fields, or falls back to record_type
  defp determine_body_actual_type(_record, body_type, _record_type) when is_binary(body_type),
    do: body_type

  defp determine_body_actual_type(record, _body_type, record_type) do
    has_response_body =
      Map.get(record, :response_text_body) || Map.get(record, :response_binary_body)

    has_request_body =
      Map.get(record, :request_text_body) || Map.get(record, :request_binary_body)

    has_legacy_body = Map.get(record, :text_body) || Map.get(record, :binary_body)

    cond do
      has_response_body && !has_legacy_body -> "response"
      has_request_body && !has_legacy_body -> "probe"
      true -> record_type
    end
  end

  # Gets appropriate field name based on body type
  defp body_field_name("probe", :storage_type), do: :request_storage_type
  defp body_field_name("response", :storage_type), do: :response_storage_type
  defp body_field_name(_, :storage_type), do: :storage_type

  defp body_field_name("probe", :body_size), do: :request_body_size
  defp body_field_name("response", :body_size), do: :response_body_size
  defp body_field_name(_, :body_size), do: :body_size

  defp body_field_name("probe", :is_truncated), do: :request_is_truncated
  defp body_field_name("response", :is_truncated), do: :response_is_truncated
  defp body_field_name(_, :is_truncated), do: :is_truncated

  # Not a column: `RewrittenBodyComponents` sets it on the record it builds
  # for a body after the pipelines that was cut for another reason.
  defp body_field_name("probe", :truncation_note), do: :request_truncation_note
  defp body_field_name("response", :truncation_note), do: :response_truncation_note
  defp body_field_name(_, :truncation_note), do: :truncation_note

  defp body_field_name("probe", :content_type), do: :request_content_type
  defp body_field_name("response", :content_type), do: :response_content_type
  defp body_field_name(_, :content_type), do: :content_type

  # Analyzes text content and returns {is_json, is_xml, is_html, has_nested}
  defp analyze_text_content(content, content_type) do
    is_json = JsonFormatter.json_content?(content_type, content)
    is_xml = XmlFormatter.xml_content?(content_type, content)
    is_html = HtmlFormatter.html_content?(content_type, content)

    has_nested =
      if is_json do
        case Jason.decode(content) do
          {:ok, json} -> JsonFormatter.has_nested_json?(json)
          _ -> false
        end
      else
        false
      end

    {is_json, is_xml, is_html, has_nested}
  end

  # Prettifies content based on detected type
  defp prettify_text_content(content, true, _is_xml, _is_html) do
    case JsonFormatter.prettify_json(content) do
      {:ok, prettified} -> {prettified, true}
      :error -> {content, false}
    end
  end

  defp prettify_text_content(content, _is_json, true, _is_html) do
    case XmlFormatter.prettify_xml(content) do
      {:ok, prettified} -> {prettified, true}
      :error -> {content, false}
    end
  end

  defp prettify_text_content(content, _is_json, _is_xml, true) do
    case HtmlFormatter.prettify_html(content) do
      {:ok, prettified} -> {prettified, true}
      :error -> {content, false}
    end
  end

  defp prettify_text_content(content, _is_json, _is_xml, _is_html), do: {content, false}
end
