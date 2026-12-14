defmodule AlterneraWeb.AlterneraCoreComponents do
  @moduledoc """
  Custom UI components for Alternera.

  These components provide consistent, reusable UI patterns across the application
  including modals, forms, tables, badges, and pagination.

  All components follow the `alternera_*` naming convention and are designed to work
  together with Tailwind CSS and dark mode support.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.ZoneSuffix, only: [zone_suffix: 1]

  require Logger

  alias Phoenix.LiveView.JS

  # Import icon from CoreComponents for use in these components
  import AlterneraWeb.CoreComponents, only: [icon: 1, format_integer: 1]

  @doc """
  Renders a modal dialog with backdrop.

  The look: a light, translucent backdrop that leaves the page behind
  readable, a bordered panel with a small shadow, the title on the left
  with a close button (×) on the right when `on_cancel` is set, and a short
  fade-and-scale when it opens and closes. Escape and × send `on_cancel`;
  a click beside the panel, on the backdrop, does nothing, so a stray click
  never throws away what the modal holds.

  The panel never grows past the viewport. The title stays at the top, the
  `:actions` float in the panel's bottom-right corner, and the body scrolls
  beneath them, so buttons belong in `:actions`: a button at the end of
  `:body` scrolls out of view with it. A
  submit button for a form that lives in `:body` points at the form with
  HTML's `form` attribute, which keeps `phx-submit`, Enter-to-submit and
  validation working from outside the `<form>` element.

  ## Examples

      <.alternera_modal :if={@show_modal} id="add-user" title="Add User" on_cancel="hide_modal">
        <:body>
          <.form for={@form} id="add-user-form" phx-submit="save">
            <.input field={@form[:email]} type="email" label="Email" />
          </.form>
        </:body>
        <:actions>
          <button type="submit" form="add-user-form" class="btn btn-primary">Save</button>
          <button type="button" phx-click="hide_modal" class="btn">Cancel</button>
        </:actions>
      </.alternera_modal>
  """
  attr :id, :string, required: true, doc: "unique identifier for the modal"
  attr :title, :string, required: true, doc: "modal title text"
  attr :on_cancel, :string, default: nil, doc: "phx-click event name for × and Escape"
  attr :on_cancel_target, :any, default: nil, doc: "phx-target for cancel event (e.g., @myself)"

  attr :close_label, :string, default: "Close", doc: "the accessible name of the × button"

  attr :show, :boolean, default: true, doc: "whether to show the modal"

  attr :size, :string,
    default: "md",
    doc: "modal size: sm, md, lg, xl, 2xl, 3xl, 4xl, full"

  attr :aria_label, :string,
    default: nil,
    doc: "accessible name for modals that render no visible title of their own"

  attr :float_header, :boolean,
    default: false,
    doc:
      "with no title, the assistant toggle and the close button float over the " <>
        "body's top-right corner instead of taking a row of their own, so a body " <>
        "with a heading of its own (the test and pipeline editors) starts at the top"

  attr :anchor, :string,
    default: nil,
    values: [nil, "center", "top"],
    doc:
      "where the panel sits: \"center\" (nil) in the viewport (a phone: at the " <>
        "bottom), or \"top\", a fixed distance from the top. A stacked modal " <>
        "and the Workbench are centred while alone and pinned once a second " <>
        "one joins (`pin`, and the `ModalStack` hook for a `stack_key`)"

  attr :pin, :boolean,
    default: false,
    doc:
      "pins the panel's top-left corner, from `sm` up, where `<html>`'s " <>
        "`--alternera-modal-pin-top` puts it (`data-modal-pin-top`, set by the hook " <>
        "that owns the modal: `Workbench` for the Workbench, which measures " <>
        "where the panel was centred before it was pinned): the panel grows " <>
        "down from there, capped at the viewport. Centred until that is set"

  attr :stack_key, :string,
    default: nil,
    doc:
      "joins the browser tab's modal stack under this key, one per thing shown " <>
        "(`pipeline:<id>`, `executions:<exchange id>`): a strip of the open " <>
        "modals' titles above the title, shown once a link inside a stacked modal " <>
        "opened another (the `ModalStack` hook, assets/js/hooks/modal_stack.js)"

  attr :stack_title, :string,
    default: nil,
    doc: "the modal's short name in the stack's strip; the key when nil"

  attr :stack_base, :string,
    default: nil,
    doc:
      "where \"Close all\" goes when this modal starts the stack: the page it " <>
        "opened over. When nil, the current URL without `stack_param`"

  attr :stack_param, :string,
    default: nil,
    doc: "the query parameter that opens this modal, left out of the default `stack_base`"

  attr :stack_home, :string,
    default: nil,
    doc:
      "the URL this modal's entry moves to when a link inside it opens another " <>
        "modal (the link's `return_to` is rewritten to it by the `ModalStack` hook), " <>
        "so the modal reopens there, beside the one it opened"

  attr :stack_patch, :list,
    default: [],
    doc:
      "the route patterns (\"/tests/:id/edit\") served by the LiveView this " <>
        "modal is on (`Live.Shared.ModalEditorNav.live_paths/1`): the strip " <>
        "patches to a stacked modal whose URL matches one instead of navigating, " <>
        "so the page stays mounted"

  attr :close_button, :boolean,
    default: true,
    doc:
      "whether the panel draws its own close button (with `on_cancel`); without it " <>
        "Escape still sends `on_cancel` and no heading row is drawn " <>
        "for the button alone (the Workbench split in panes, whose tabs and " <>
        "panes close themselves)"

  attr :body_class, :any,
    default: nil,
    doc:
      "the body's classes in place of its own padding and scrolling, for a body " <>
        "that lays out and scrolls its parts itself (the Workbench's panes)"

  slot :tab_bar,
    doc:
      "a row above the title in the stack strip's look, for a panel that holds " <>
        "tabs of its own (the Workbench, `AlterneraWeb.WorkbenchLive`)"

  slot :title_extra,
    doc:
      "content beside the title, such as who else is in the document: one row, " <>
        "cut off rather than wrapped"

  slot :title_center,
    doc:
      "content centred on the panel in the title's row, whatever the title's " <>
        "length; below the title in a narrow panel (`alternera-modal-title-row`)"

  slot :body,
    required: true,
    doc: "modal body content; scrolls on its own when taller than the screen"

  slot :actions,
    doc:
      "modal action buttons, floating in the bottom-right corner over the scrolling body. " <>
        "A submit button for a form in :body names it with form=\"<form id>\""

  def alternera_modal(assigns) do
    has_title? = present?(assigns.title)
    close_row? = not is_nil(assigns.on_cancel) and assigns.close_button

    assigns =
      assigns
      |> assign(:size_class, size_class(assigns.size))
      |> assign(:top?, assigns.anchor == "top")
      |> assign(:has_title, has_title?)
      |> assign(:close_row, close_row?)
      |> assign(:labelledby, has_title? && "#{assigns.id}-title")
      # A hidden modal renders nothing, so it needs no name yet: a dialog
      # whose title follows what it opens for (empty while closed) is not
      # one without a title.
      |> assign(
        :label,
        assigns.show == true and not has_title? and
          accessible_name(assigns.id, assigns.aria_label)
      )

    ~H"""
    <div
      :if={@show}
      id={@id}
      class="relative z-50"
      aria-labelledby={@labelledby}
      aria-label={@label}
      role="dialog"
      aria-modal="true"
      phx-hook="ModalFocus"
      phx-window-keydown={@on_cancel}
      phx-key="escape"
      phx-target={@on_cancel_target}
      phx-mounted={show_modal_transition(@id)}
      phx-remove={hide_modal_transition(@id)}
    >
      <%!-- Background backdrop: light and translucent, so the page the
           modal opened over stays readable behind it. --%>
      <div
        id={"#{@id}-backdrop"}
        class="fixed inset-0 bg-zinc-50/90 dark:bg-zinc-600/90 transition-opacity"
        aria-hidden="true"
      >
      </div>

      <%!-- The panel is capped at the viewport and scrolls its body, not the
           overlay: the title and the floating :actions stay on screen however
           tall the body is, so Save/Cancel never need scrolling to. The
           caps match the gutter around the panel: p-4 (2rem) on a phone,
           sm:my-8 (4rem) above it, and for size "full" from `sm` up the
           same gap above and below as at its sides (app.css,
           `--alternera-modal-gutter`). dvh, so a phone's collapsing address
           bar cannot push the buttons under the browser chrome. --%>
      <div class="fixed inset-0 z-10 overflow-y-auto">
        <%!-- Centred (a phone: at the bottom), or at the top with anchor
             "top". A pinned modal (`pin`, or a stack that has held two:
             `data-stack-row`) keeps, from `sm` up, the top-left corner it
             had when it was pinned, so a bigger modal shown in its place
             grows down from there instead of moving: app.css, from what
             its hook puts on <html>. --%>
        <div
          id={"#{@id}-row"}
          data-modal-pinned={@pin && "true"}
          data-stack-row={@stack_key && "true"}
          class={[
            "flex min-h-full justify-center p-4 text-center sm:p-0",
            if(@top?, do: "items-start", else: "items-end sm:items-center")
          ]}
        >
          <%!-- Modal panel. focus_wrap keeps Tab inside the dialog, which is what
               makes aria-modal="true" true; the ModalFocus hook above moves
               focus in on open and puts it back on close. `contents` so the
               wrapper generates no box of its own and the panel keeps
               participating in the centering flex container. --%>
          <.focus_wrap id={"#{@id}-focus"} class="contents">
            <div
              id={"#{@id}-panel"}
              data-modal-panel
              data-stack-panel={@stack_key && "true"}
              data-modal-size={@size}
              class={[
                "relative flex max-h-[calc(100dvh-2rem)] transform flex-col overflow-hidden rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-800 text-left shadow-sm transition-all w-full sm:my-8 sm:max-h-[calc(100dvh-4rem)]",
                @size_class
              ]}
            >
              <%!-- The modal stack's strip. The hook owns its content and
                   shows it only when more than this modal is on the stack. --%>
              <div
                :if={@stack_key}
                id={"#{@id}-stack"}
                phx-hook="ModalStack"
                phx-update="ignore"
                class="hidden shrink-0 border-b border-gray-200 bg-gray-50 px-4 py-2 dark:border-gray-700 dark:bg-gray-900/40 sm:px-6"
                data-stack-key={@stack_key}
                data-stack-title={@stack_title || @stack_key}
                data-stack-base={@stack_base}
                data-stack-param={@stack_param}
                data-stack-home={@stack_home}
                data-stack-modal={@id}
                data-stack-size={@size}
                data-stack-cancel={@on_cancel}
                data-stack-patch={@stack_patch != [] && Enum.join(@stack_patch, " ")}
              >
              </div>
              <div
                :if={@tab_bar != []}
                id={"#{@id}-tab-bar"}
                class="shrink-0 border-b border-gray-200 bg-gray-50 px-4 py-2 dark:border-gray-700 dark:bg-gray-900/40 sm:px-6"
              >
                {render_slot(@tab_bar)}
              </div>
              <div
                :if={@has_title or (@close_row && !@float_header)}
                class={
                  [
                    "flex shrink-0 items-center gap-x-4 gap-y-2 bg-white dark:bg-gray-800 px-4 sm:px-6",
                    # Under a tab bar (the Workbench) the bar's border is the
                    # top already: less room above the title.
                    if(@tab_bar != [], do: "pt-2", else: "pt-4"),
                    if(@has_title, do: "justify-between", else: "justify-end"),
                    @title_center != [] && "alternera-modal-title-row flex-wrap"
                  ]
                }
              >
                <%!-- A title of one long word (a URL, the Workbench's exchange
                     heading) wraps anywhere rather than push the close
                     button out of the panel. --%>
                <h2
                  :if={@has_title}
                  class={[
                    "min-w-0 [overflow-wrap:anywhere] text-base md:text-lg font-semibold leading-6 text-gray-900 dark:text-gray-100",
                    @title_center != [] && "alternera-modal-title-side"
                  ]}
                  id={"#{@id}-title"}
                >
                  {@title}
                </h2>
                <div
                  :if={@title_extra != []}
                  id={"#{@id}-title-extra"}
                  class="flex h-6 min-w-0 flex-1 items-center overflow-hidden"
                >
                  {render_slot(@title_extra)}
                </div>
                <div
                  :if={@title_center != []}
                  id={"#{@id}-title-center"}
                  class="alternera-modal-title-center flex justify-center"
                >
                  {render_slot(@title_center)}
                </div>
                <%!-- Under a tab bar the controls (a 40px close button) do
                     not make the row taller than the title: they hang
                     into the body below, drawn over it (`relative z-10`;
                     else the body, after them, covers the Assistant
                     button's bottom). Not with a title centre: the row is
                     then a size container, which cuts what hangs out of
                     it. --%>
                <div class={[
                  "ml-auto flex items-center gap-1",
                  (@tab_bar != [] and @title_center == []) && "relative z-10 -my-2",
                  if(@title_center != [],
                    do: "alternera-modal-title-side justify-end",
                    else: "shrink-0"
                  )
                ]}>
                  <.modal_assistant_toggle id={@id} />
                  <button
                    :if={@close_row}
                    id={"#{@id}-close-x"}
                    type="button"
                    phx-click={@on_cancel}
                    phx-target={@on_cancel_target}
                    class="-mr-2 shrink-0 rounded p-2 text-gray-500 hover:opacity-60 dark:text-gray-400"
                    aria-label={@close_label}
                    title={@close_label != "Close" && @close_label}
                  >
                    <.icon name="hero-x-mark-solid" class="size-5" />
                  </button>
                </div>
              </div>
              <%!-- A modal without a heading row still offers the assistant,
                   in the panel's top-right corner. --%>
              <div
                :if={!(@has_title || @close_row) && @tab_bar == []}
                class="absolute right-3 top-3 z-10"
              >
                <.modal_assistant_toggle id={@id} />
              </div>
              <%!-- `float_header`: the controls over the body's top-right
                   corner, below a tab bar, above a sticky heading (z-20). --%>
              <div
                :if={@float_header && @close_row && !@has_title}
                class="relative z-30 shrink-0"
              >
                <div class="absolute right-4 top-4 flex items-center gap-1 sm:right-6">
                  <.modal_assistant_toggle id={@id} />
                  <button
                    id={"#{@id}-close-x"}
                    type="button"
                    phx-click={@on_cancel}
                    phx-target={@on_cancel_target}
                    class="-mr-2 shrink-0 rounded p-2 text-gray-500 hover:opacity-60 dark:text-gray-400"
                    aria-label={@close_label}
                    title={@close_label != "Close" && @close_label}
                  >
                    <.icon name="hero-x-mark-solid" class="size-5" />
                  </button>
                </div>
              </div>
              <div
                id={"#{@id}-body"}
                class={
                  @body_class ||
                    [
                      "min-h-0 flex-1 overflow-y-auto bg-white dark:bg-gray-800 px-4 text-left sm:px-6",
                      if(@has_title or @on_cancel, do: "pt-4", else: "pt-8 sm:pt-6"),
                      if(@actions != [], do: "pb-28 sm:pb-20", else: "pb-4")
                    ]
                }
              >
                {render_slot(@body)}
              </div>
              <%!-- The actions float over the bottom-right corner of the body
                   instead of taking a full-width footer row. They wrap rather
                   than overflow the panel; the body's bottom padding lets its
                   last line scroll clear of one row on a wide screen and of
                   two on a phone, where three or four buttons wrap. --%>
              <div
                :if={@actions != []}
                id={"#{@id}-actions"}
                class="absolute bottom-3 right-6 z-10 flex max-w-[calc(100%-3rem)] flex-row-reverse flex-wrap items-center gap-3 rounded-lg bg-white/90 p-2 shadow-lg ring-1 ring-gray-900/10 backdrop-blur-sm dark:bg-gray-800/90 dark:ring-white/10"
              >
                {render_slot(@actions)}
              </div>
            </div>
          </.focus_wrap>
        </div>
      </div>
    </div>
    """
  end

  # The assistant sidebar's toggle (spec 057) inside every modal: the
  # navbar's own toggle is under the modal's backdrop. A modal has no
  # current user, so the button is always rendered and shown by CSS only
  # where the navbar's toggle exists (`#assistant-toggle`, a super admin
  # while the assistant is available; assets/css/app.css). It clicks the
  # navbar's toggle, so the event reaches the page's LiveView, which owns
  # the sidebar, from a modal the Workbench (a LiveView of its own,
  # `WorkbenchLive`) draws too.
  attr :id, :string, required: true

  defp modal_assistant_toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-assistant-toggle"}
      phx-click={JS.dispatch("click", to: "#assistant-toggle")}
      title="Assistant"
      aria-label="Assistant"
      class="modal-assistant-toggle hidden items-center gap-1.5 rounded-md border border-transparent bg-gray-100 px-2.5 py-1 text-xs text-gray-600 hover:bg-gray-200 hover:text-gray-900 dark:border-gray-600 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 dark:hover:text-white"
    >
      <.icon name="hero-sparkles" class="w-3.5 h-3.5" />
      <span class="hidden sm:inline">Assistant</span>
    </button>
    """
  end

  # Opening and closing: the backdrop fades, the panel fades and scales up
  # from slightly below. Run by the client as the modal is added to and
  # removed from the page, so a server-driven `:if` animates too.
  defp show_modal_transition(id) do
    %JS{}
    |> JS.transition({"transition-opacity ease-out duration-300", "opacity-0", "opacity-100"},
      to: "##{id}-backdrop",
      time: 300
    )
    |> JS.transition(
      {"transition-all transform ease-out duration-300",
       "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
       "opacity-100 translate-y-0 sm:scale-100"},
      to: "##{id}-panel",
      time: 300
    )
  end

  defp hide_modal_transition(id) do
    %JS{}
    |> JS.transition({"transition-opacity ease-in duration-200", "opacity-100", "opacity-0"},
      to: "##{id}-backdrop",
      time: 200
    )
    |> JS.transition(
      {"transition-all transform ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
       "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"},
      to: "##{id}-panel",
      time: 200
    )
  end

  defp size_class("sm"), do: "sm:max-w-sm"
  defp size_class("lg"), do: "sm:max-w-xl"
  defp size_class("xl"), do: "sm:max-w-2xl"
  defp size_class("2xl"), do: "sm:max-w-4xl"
  defp size_class("3xl"), do: "sm:max-w-6xl"
  defp size_class("4xl"), do: "sm:max-w-[92%] max-w-[1600px]"
  defp size_class("full"), do: "sm:max-w-[98%] max-w-[2000px]"
  defp size_class(_md_or_unknown), do: "sm:max-w-lg"

  # A modal with no visible title needs an aria_label, and an empty one is not a
  # label — `"" || "Dialog"` is `""` in Elixir, which renders aria-label="" and
  # leaves the dialog with no accessible name at all. Fall back to something
  # announceable, but say so: every such dialog reads as "Dialog" and is
  # indistinguishable from every other.
  defp accessible_name(id, aria_label) do
    if present?(aria_label) do
      aria_label
    else
      Logger.warning(
        "alternera_modal #{inspect(id)} renders no visible title and no aria_label, " <>
          "so it has no accessible name of its own; pass aria_label to name it"
      )

      "Dialog"
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc """
  Renders an inline form with ESC key support for cancellation.

  This component wraps a form that appears inline (not in a modal) and adds
  keyboard support so users can press ESC to cancel editing.

  ## Examples

      <.alternera_inline_form
        id="edit-name-form"
        for={@form}
        phx-submit="save"
        phx-change="validate"
        on_cancel="cancel_edit"
        on_cancel_target={@myself}
      >
        <.input field={@form[:name]} type="text" label="Name" />
        <:actions>
          <button type="submit">Save</button>
        </:actions>
      </.alternera_inline_form>
  """
  attr :id, :string, required: true, doc: "unique identifier for the form"
  attr :for, :any, default: nil, doc: "the form data structure"
  attr :as, :atom, default: nil, doc: "the form name"
  attr :on_cancel, :string, required: true, doc: "phx-click event name for cancel/ESC key"
  attr :on_cancel_target, :any, default: nil, doc: "phx-target for cancel event (e.g., @myself)"
  attr :class, :string, default: nil, doc: "additional CSS classes for the form"
  attr :rest, :global, include: ~w(phx-submit phx-change phx-target autocomplete)

  slot :inner_block, required: true, doc: "form fields and content"
  slot :actions, doc: "form action buttons (Save/Cancel)"

  # A plain <form>, not <.form>. Without an `action`, `form/1` renders nothing
  # but `<form {@attrs}>` — no CSRF token, no hidden method — and it fuses
  # every attribute into that one spread. `for` changes on every validation
  # round trip, so each keystroke re-sent the id, the event names and the
  # targets with it: about 140 bytes of a 320-byte diff. Written out, each
  # attribute diffs on its own. `for` and `as` stay accepted for the callers;
  # the fields read their names from the form assign, not from this tag.
  #
  # phx-target: `<.form>` merged `@rest` last, so a target given there wins
  # over `on_cancel_target`; `rest_target/2` keeps that.
  def alternera_inline_form(assigns) do
    ~H"""
    <form
      id={@id}
      class={@class}
      phx-window-keydown={@on_cancel}
      phx-key="escape"
      phx-target={rest_target(@rest, @on_cancel_target)}
      {Map.delete(@rest, :"phx-target")}
    >
      {render_slot(@inner_block)}
      <div :if={@actions != []} class="flex justify-end space-x-3 mt-4">
        {render_slot(@actions)}
      </div>
    </form>
    """
  end

  defp rest_target(rest, default), do: Map.get(rest, :"phx-target", default)

  @doc """
  Renders tab navigation with active state handling.

  ## Examples

      <.alternera_tabs active={@active_tab} on_change="switch_tab">
        <:tab id="user" label="Personal Settings" />
        <:tab id="security" label="Security" />
        <:tab id="api" label="API & Integration" />
      </.alternera_tabs>

      <%!-- Tab content --%>
      <div :if={@active_tab == "user"}>
        ...
      </div>
  """
  attr :active, :string, required: true, doc: "the currently active tab id"
  attr :on_change, :string, required: true, doc: "phx-click event name for tab changes"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :id, :string, default: "tabs", doc: "unique id for the tabs container"
  attr :target, :any, default: nil, doc: "phx-target for `on_change`, in a LiveComponent"

  attr :size, :string,
    default: "md",
    values: ~w(md sm page),
    doc:
      "`sm` is a compact sub-tab bar inside a panel: small text, tight tabs, no bottom margin; " <>
        "`page` is a record page's bar (a system, a person, a request): wider tabs, each with an " <>
        "optional count"

  attr :nav_label, :string,
    default: "Tabs",
    doc: "accessible name for the tab bar — pages with more than one tab bar must differ here"

  slot :tab, required: true do
    attr :id, :string, required: true
    attr :label, :string, required: true
    attr :count, :any, doc: "a number shown beside the label (`nil` shows none)"

    attr :mark, :atom,
      doc:
        "a dot before the label: `:done` (sky, nothing missing) or `:missing` (orange); nil shows none"
  end

  def alternera_tabs(assigns) do
    # Each tab carries its own `active?` so a switch re-sends only the two tabs
    # that flip. Reading `@active` inside the loop made every tab depend on it,
    # and every tab re-sent its full class string on every switch, twice over
    # with the overflow menu. Plain maps, not the slot entries: see
    # `alternera_simple_table/1`.
    assigns =
      assigns
      |> assign(
        :tab_states,
        Enum.map(
          assigns.tab,
          &%{
            id: &1.id,
            label: &1.label,
            count: &1[:count],
            mark: &1[:mark],
            active?: &1.id == assigns.active
          }
        )
      )
      |> assign(
        :tab_class,
        case assigns.size do
          "sm" -> "alternera-tab-sm px-3 py-2"
          "page" -> "px-3.5 py-2.5 inline-flex items-center gap-2"
          _ -> "px-1 py-2"
        end
      )

    ~H"""
    <div
      id={@id}
      phx-hook="OverflowTabs"
      class={[
        "relative border-b border-gray-200 dark:border-gray-700",
        @size in ["md", "page"] && "mb-6",
        @class
      ]}
    >
      <nav
        data-tabs-nav
        aria-label={@nav_label}
        class={[
          "-mb-px flex items-center",
          case @size do
            "sm" -> "gap-x-0.5"
            "page" -> "gap-x-1"
            _ -> "gap-x-3 sm:gap-x-6"
          end
        ]}
      >
        <%!-- All tabs (JS will hide overflow ones) --%>
        <%!-- While the switch round-trip is in flight (>200ms), a spinner
             fades in just left of the tab name (absolutely positioned, so
             the name never shifts). It is anchored to the name, not the
             button: from the button's edge it lands on the tab before. --%>
        <button
          :for={tab <- @tab_states}
          data-tab-item
          phx-click={@on_change}
          phx-value-tab={tab.id}
          phx-target={@target}
          class={[
            "alternera-tab phx-click-loading:cursor-wait",
            @tab_class,
            tab.active? && "alternera-tab-active"
          ]}
        >
          <span
            :if={tab.mark}
            class="alternera-tab-mark"
            data-mark={tab.mark}
            title={
              if tab.mark == :missing, do: "Something required is missing", else: "Nothing missing"
            }
          ></span>
          <span class="relative inline-block">
            <.icon name="hero-arrow-path" class="delayed-spinner-inline animate-spin" />
            {tab.label}<span :if={tab.mark == :missing} class="sr-only">, something missing</span>
          </span>
          <span :if={tab.count} class="alternera-count">{tab.count}</span>
        </button>

        <%!-- More dropdown (hidden by default, JS shows when needed) --%>
        <div class="sm:relative hidden flex-shrink-0" data-more-button>
          <button
            type="button"
            phx-click={JS.toggle_class("hidden", to: "##{@id}-dropdown")}
            class={["alternera-tab inline-flex items-center gap-1", @tab_class]}
          >
            <span data-more-label class="hidden sm:inline">More</span>
            <.icon name="hero-chevron-down" class="w-4 h-4" />
          </button>
          <div
            id={"#{@id}-dropdown"}
            data-more-menu
            phx-click-away={JS.add_class("hidden", to: "##{@id}-dropdown")}
            class="hidden absolute left-0 right-0 sm:left-auto sm:right-0 top-full mt-1 z-50 sm:min-w-[200px] bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg py-1"
          >
            <button
              :for={tab <- @tab_states}
              data-menu-tab-item
              phx-click={
                JS.add_class("hidden", to: "##{@id}-dropdown")
                |> JS.push(@on_change, tab_push_opts(tab.id, @target))
              }
              class={[
                "hidden w-full text-left px-4 py-2 text-sm hover:bg-gray-100 dark:hover:bg-gray-700 phx-click-loading:cursor-wait",
                tab.active? && "text-blue-600 dark:text-blue-400 bg-blue-50 dark:bg-blue-900/20",
                !tab.active? && "text-gray-700 dark:text-gray-300"
              ]}
            >
              <span class="relative inline-block">
                <.icon name="hero-arrow-path" class="delayed-spinner-inline animate-spin" />
                {tab.label}
              </span>
            </button>
          </div>
        </div>
      </nav>
    </div>
    """
  end

  defp tab_push_opts(tab_id, nil), do: [value: %{tab: tab_id}]
  defp tab_push_opts(tab_id, target), do: [value: %{tab: tab_id}, target: target]

  @doc """
  Renders a simple data table with consistent styling and optional empty state.

  This component is designed for basic admin tables with static data.
  For complex tables with streams, expandable rows, or real-time updates,
  use specialized components like `http_exchange_table` or `mock_table`.

  ## Examples

      <.alternera_simple_table id="users-table" rows={@users} empty_message="No users found">
        <:col :let={user} label="Name">{user.name}</:col>
        <:col :let={user} label="Email">{user.email}</:col>
        <:col :let={user} label="Actions">
          <button phx-click="edit" phx-value-id={user.id}>Edit</button>
        </:col>
      </.alternera_simple_table>

  For datetime columns with timezone support:

      <.alternera_simple_table id="users-table" rows={@users} timezone={@timezone}>
        <:col :let={user} label="Name">{user.name}</:col>
        <:col :let={user} label="Created" type="datetime" field={:inserted_at} />
        <:col :let={user} label="Last Sign In" type="datetime" field={:last_signed_in_at} />
      </.alternera_simple_table>

  ## Sorting

  To enable sorting, provide `sort_field`, `sort_direction`, and `sort_event` attributes.
  Mark columns as sortable with `sortable={true}` and specify the field with `field={:field_name}`.

      <.alternera_simple_table
        id="users-table"
        rows={@users}
        sort_field={@sort_field}
        sort_direction={@sort_direction}
        sort_event="sort"
      >
        <:col :let={user} label="Name" field={:name} sortable={true}>{user.name}</:col>
        <:col :let={user} label="Email" field={:email} sortable={true}>{user.email}</:col>
        <:col :let={user} label="Actions">Actions here</:col>
      </.alternera_simple_table>
  """
  attr :id, :string, required: true, doc: "unique identifier for the table"
  attr :rows, :list, required: true, doc: "list of data rows to display"

  attr :row_id, :any,
    default: nil,
    doc: "function returning a row's own id for `data-row-id`; defaults to the row's `:id` field"

  attr :empty_message, :string, default: "No items found", doc: "message when rows is empty"
  attr :class, :string, default: nil, doc: "additional CSS classes for the table container"
  attr :timezone, :string, default: "UTC", doc: "timezone for datetime columns"

  attr :sort_field, :atom,
    default: nil,
    doc: "currently sorted field (atom, e.g. :name or :inserted_at)"

  attr :sort_direction, :atom,
    default: :asc,
    values: [:asc, :desc],
    doc: "current sort direction"

  attr :sort_event, :string,
    default: nil,
    doc: "event name for sorting (receives phx-value-field and phx-value-direction)"

  attr :sort_target, :any, default: nil, doc: "phx-target for sort event (e.g., @myself)"

  attr :row_navigate, :any,
    default: nil,
    doc: "function that takes a row and returns a navigate URL, making the entire row clickable"

  attr :row_label, :any,
    default: nil,
    doc: "function that takes a row and returns an aria-label string for the row link"

  attr :resizable, :boolean,
    default: true,
    doc: "whether columns can be resized by dragging"

  attr :bordered, :boolean,
    default: false,
    doc: "whether to show borders between columns and around the table"

  attr :min_width, :string,
    default: nil,
    doc:
      "Tailwind min-width class (e.g. \"min-w-[64rem]\") the row area may not shrink below. " <>
        "Give one to any table with a flexible column holding unbreakable content — a " <>
        "certificate subject, a fingerprint, a URL. Without it `flex-1 min-w-0` shrinks to " <>
        "nothing on a narrow viewport and `break-all` content stacks one character per line; " <>
        "with it the table scrolls horizontally inside its own card instead."

  slot :col, required: true do
    attr :label, :string, required: true
    attr :class, :string, doc: "additional CSS classes for the column (th and td)"
    attr :type, :string, doc: "column type: nil (default) or 'datetime'"
    attr :field, :atom, doc: "field name for sorting and datetime columns"
    attr :sortable, :boolean, doc: "whether this column is sortable"
  end

  def alternera_simple_table(assigns) do
    # Nothing in the template binds a local (`<% x = ... %>`): HEEx cannot
    # change-track a dynamic that reads one, so each used to be re-sent on
    # every render, and one inside the row loop re-sent every row whole —
    # unchanged rows included — whenever a single cell moved.
    #
    # The columns are flattened into plain maps for the same reason as in
    # `alternera_expandable_table/1`: a `:col` slot entry carries an
    # `inner_block` closure, and closures built on different renders never
    # compare equal, so anything iterating the slot entries themselves is
    # re-sent in full. Header cells and each body cell's attributes read the
    # map; only the cell content still needs the slot.
    #
    # `is_stream` goes in untracked: a call site passes a stream or a list by
    # construction, so after the first render there is nothing to re-send, and
    # a tracked assign would mark it changed on every invocation.
    assigns =
      assigns
      |> Map.put(:is_stream, is_struct(assigns.rows, Phoenix.LiveView.LiveStream))
      |> assign(:col_states, simple_table_col_states(assigns))

    ~H"""
    <div class={@class}>
      <div
        id={"resizable-table-#{@id}"}
        phx-hook={@resizable && "ResizableTable"}
        data-table-id={@id}
        data-palette-table
        class={[
          "alternera-card overflow-hidden",
          @bordered && "border border-gray-200 dark:border-gray-600"
        ]}
      >
        <div class="overflow-x-auto">
          <%!-- Flexbox-based table for responsive column hiding --%>
          <div class={["w-full", @min_width || "min-w-0"]}>
            <%!-- Header row --%>
            <div class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500 relative">
              <div class={["flex items-center w-full", @resizable && "pr-6"]}>
                <div
                  :for={col <- @col_states}
                  data-col-id={col.id}
                  class={[
                    "px-4 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider relative overflow-hidden",
                    col.sortable? &&
                      "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none",
                    col.class
                  ]}
                  phx-click={col.sortable? && @sort_event}
                  role={col.sortable? && "button"}
                  tabindex={col.sortable? && "0"}
                  phx-keydown={col.sortable? && @sort_event}
                  phx-key={col.sortable? && "Enter"}
                  phx-target={col.sortable? && @sort_target}
                  phx-value-field={col.sortable? && col.field}
                  phx-value-direction={col.direction}
                >
                  <%!-- A column fitted to the window can be narrower than its
                       label (the LayoutTable hook's LABEL_CAP): the label
                       ends in an ellipsis, keeping five characters before
                       the zone and sort arrow are clipped instead, and its
                       title names it (the cell's title is the reason sorting
                       is off). --%>
                  <span class="inline-flex max-w-full items-center gap-1 whitespace-nowrap">
                    <span data-col-label class="truncate min-w-[5ch]" title={col.label}>{col.label}</span>
                    <%= if col.datetime? do %>
                      <.zone_suffix timezone={@timezone} />
                    <% end %>
                    <%= if col.sortable? do %>
                      <.sort_indicator
                        field={col.field}
                        sort_field={@sort_field}
                        sort_direction={@sort_direction}
                      />
                    <% end %>
                  </span>
                  <%= if @resizable do %>
                    <div
                      data-resize-handle={col.id}
                      class="resize-handle absolute right-0 top-3 bottom-3 w-0.5 cursor-col-resize bg-gray-300/25 hover:bg-blue-500/60 hover:w-1 transition-all z-10"
                    >
                    </div>
                  <% end %>
                </div>
              </div>
              <%= if @resizable do %>
                <button
                  type="button"
                  data-palette-section="Actions"
                  aria-label="Reset column widths"
                  class="reset-column-widths absolute right-0 top-0 bottom-0 flex items-center justify-center px-3 text-gray-400/70 hover:text-blue-500 bg-gray-100 dark:bg-gray-700/90 border-none cursor-pointer transition-colors z-20"
                  title="Reset column widths"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                    stroke-width="1.5"
                    stroke="currentColor"
                    class="w-3.5 h-3.5"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      d="M9 4.5v15m6-15v15m-10.875 0h15.75c.621 0 1.125-.504 1.125-1.125V5.625c0-.621-.504-1.125-1.125-1.125H4.125C3.504 4.5 3 5.004 3 5.625v12.75c0 .621.504 1.125 1.125 1.125Z"
                    />
                  </svg>
                </button>
              <% end %>
            </div>
            <%!-- Body rows - supports both lists and streams --%>
            <div
              id={@id}
              phx-update={@is_stream && "stream"}
              class="divide-y divide-white bg-white dark:divide-gray-800 dark:bg-gray-800"
            >
              <%= if !@is_stream && @rows == [] do %>
                <div class="px-6 py-12 text-center text-sm text-gray-500 dark:text-gray-300">
                  {@empty_message}
                </div>
              <% else %>
                <%= for row_entry <- @rows do %>
                  <%= if @row_navigate do %>
                    <.link
                      id={simple_table_dom_id(row_entry, @is_stream)}
                      data-row-id={
                        simple_table_row_id(@row_id, simple_table_row(row_entry, @is_stream))
                      }
                      navigate={@row_navigate.(simple_table_row(row_entry, @is_stream))}
                      aria-label={@row_label && @row_label.(simple_table_row(row_entry, @is_stream))}
                      class={[
                        "flex items-center w-full hover:bg-gray-50 dark:hover:bg-gray-700/50 cursor-pointer",
                        @resizable && "pr-6"
                      ]}
                    >
                      <div
                        :for={{state, col} <- Enum.zip(@col_states, @col)}
                        data-col-id={state.id}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          state.class
                        ]}
                      >
                        <%= if state.datetime_field do %>
                          {format_table_datetime(
                            Map.get(simple_table_row(row_entry, @is_stream), state.datetime_field),
                            @timezone
                          )}
                        <% else %>
                          {render_slot(col, simple_table_row(row_entry, @is_stream))}
                        <% end %>
                      </div>
                    </.link>
                  <% else %>
                    <div
                      id={simple_table_dom_id(row_entry, @is_stream)}
                      data-row-id={
                        simple_table_row_id(@row_id, simple_table_row(row_entry, @is_stream))
                      }
                      data-palette-row
                      class={[
                        "flex items-center w-full hover:bg-gray-50 dark:hover:bg-gray-700/50",
                        @resizable && "pr-6"
                      ]}
                    >
                      <div
                        :for={{state, col} <- Enum.zip(@col_states, @col)}
                        data-col-id={state.id}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          state.class
                        ]}
                      >
                        <%= if state.datetime_field do %>
                          {format_table_datetime(
                            Map.get(simple_table_row(row_entry, @is_stream), state.datetime_field),
                            @timezone
                          )}
                        <% else %>
                          {render_slot(col, simple_table_row(row_entry, @is_stream))}
                        <% end %>
                      </div>
                    </div>
                  <% end %>
                <% end %>
              <% end %>
            </div>
            <%!-- The stream's empty state sits after the container, not in it:
                 see the same div in `alternera_expandable_table/1`. --%>
            <div
              :if={@is_stream}
              id={"#{@id}-empty"}
              class="alternera-stream-empty px-6 py-12 text-center text-sm text-gray-500 dark:text-gray-300"
            >
              {@empty_message}
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # A stream yields `{dom_id, row}`; a plain list yields the row itself.
  defp simple_table_row({_dom_id, row}, true), do: row
  defp simple_table_row(row, false), do: row

  defp simple_table_dom_id({dom_id, _row}, true), do: dom_id
  defp simple_table_dom_id(_row, false), do: nil

  # The `:col` slot flattened into plain maps of primitives — see the comment
  # at the top of `alternera_simple_table/1` for why.
  defp simple_table_col_states(assigns) do
    %{col: cols, sort_event: sort_event, sort_field: sort_field, sort_direction: sort_direction} =
      assigns

    Enum.map(cols, fn col ->
      sortable? = !!(col[:sortable] && sort_event)

      %{
        id: slugify_col_id(col.label),
        label: col.label,
        class: simple_table_col_class(col[:class]),
        datetime?: col[:type] == "datetime",
        datetime_field: col[:type] == "datetime" && col[:field],
        field: col[:field],
        sortable?: sortable?,
        direction: sortable? && toggle_sort_direction(sort_field, sort_direction, col[:field])
      }
    end)
  end

  # Helper to convert column class to flex-compatible classes
  # Handles width classes and adds flex-shrink-0 for fixed columns
  defp simple_table_col_class(nil), do: "flex-1 min-w-0"

  defp simple_table_col_class(class) when is_binary(class) do
    # Check if class has a width specification
    has_width = String.contains?(class, "w-")

    if has_width do
      # Fixed width column - add flex-shrink-0 if not present
      if String.contains?(class, "flex-shrink-0") do
        class
      else
        "#{class} flex-shrink-0"
      end
    else
      # No width - make it flexible
      "#{class} flex-1 min-w-0"
    end
  end

  # Convert column label to a valid CSS/HTML ID
  # `data-row-id` carries a row's OWN id, the same way
  # `AlterneraWeb.AlterneraExpandableTable` stamps it, so a test can read
  # which rows a list is showing without matching on rendered text. Falls back
  # to the row's `:id` field, which most callers already have; a row with
  # neither simply omits the attribute.
  defp simple_table_row_id(nil, row), do: row |> Map.get(:id) |> row_id_string()

  defp simple_table_row_id(fun, row) when is_function(fun, 1),
    do: row |> fun.() |> row_id_string()

  defp row_id_string(nil), do: nil
  defp row_id_string(value), do: to_string(value)

  defp slugify_col_id(label) when is_binary(label) do
    label
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  # Sort indicator component for table headers
  defp sort_indicator(assigns) do
    ~H"""
    <span class="inline-flex items-center">
      <%= if @field == @sort_field do %>
        <%= if @sort_direction == :asc do %>
          <.icon
            name="hero-chevron-up"
            class="size-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
          />
        <% else %>
          <.icon
            name="hero-chevron-down"
            class="size-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
          />
        <% end %>
      <% else %>
        <.icon
          name="hero-chevron-up-down"
          class="size-4 text-gray-400 group-hover:text-gray-600 dark:group-hover:text-gray-300"
        />
      <% end %>
    </span>
    """
  end

  # Helper to toggle sort direction
  defp toggle_sort_direction(current_field, current_direction, clicked_field) do
    if current_field == clicked_field do
      if current_direction == :asc, do: "desc", else: "asc"
    else
      "asc"
    end
  end

  defp format_table_datetime(nil, _timezone), do: "-"

  defp format_table_datetime({{y, m, d}, {h, min, s}}, timezone) do
    {:ok, naive} = NaiveDateTime.new(y, m, d, h, min, s)
    format_table_datetime(DateTime.from_naive!(naive, "Etc/UTC"), timezone)
  end

  defp format_table_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local_time} ->
        Calendar.strftime(local_time, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
    end
  end

  @doc """
  Renders a detail list (key-value pairs) commonly used in detail views and
  expanded rows. The label and value colours come from the `alternera-detail-label`
  and `alternera-detail-value` classes; a colour utility on one item's `class` (the
  value) or `label_class` (the label) wins over them.

  ## Layouts

  `layout="grid"` (the default) puts the label above the value, in `cols`
  columns from the `sm` breakpoint up (1, 2, 3 or 4):

      <.alternera_detail_list>
        <:item label="Request ID">{@exchange.id}</:item>
        <:item label="Method" class="font-mono">{@exchange.method}</:item>
        <:item label="URL" class="break-all">{@exchange.url}</:item>
      </.alternera_detail_list>

      <.alternera_detail_list cols={3} size="xs" class="p-4 rounded-md">
        <:item label="Files" class="text-2xl font-semibold">{@count}</:item>
      </.alternera_detail_list>

  At `size="xs"` the grid label is `text-xs` and the value takes its size
  from the list (`text-xs`) unless the item's `class` sets one.

  `layout="rows"` puts the label left and the value right, one row per item;
  `row_class` and `title` go on the row:

      <.alternera_detail_list layout="rows">
        <:item label="Test Name" class="font-medium">{@test.name}</:item>
        <:item :if={@delay} label="Delay" class="text-amber-600" title="Added by a rule">
          {@delay} ms
        </:item>
      </.alternera_detail_list>

  Rows built by a helper component go in the inner block as `<.detail_row>`s;
  they render after the `<:item>`s:

      <.alternera_detail_list layout="rows" size="xs">
        <.my_stat label="P95" value={@p95} />
        <.detail_row label="Total" class="font-mono">{@total}</.detail_row>
      </.alternera_detail_list>

  `layout="inline"` puts a fixed-width label (`label_width`) before the
  value; a `stacked` item puts its label above the value under a rule, for a
  block such as headers or a body preview:

      <.alternera_detail_list layout="inline" label_width="w-24">
        <:item label="Status" class="font-mono">{@status}</:item>
        <:item label="Headers" stacked>
          <pre>{@headers}</pre>
        </:item>
      </.alternera_detail_list>
  """
  attr :layout, :string, default: "grid", values: ["grid", "rows", "inline"]
  attr :size, :string, default: "sm", values: ["sm", "xs"]
  attr :cols, :integer, default: 2, values: [1, 2, 3, 4], doc: "grid columns from `sm` up"
  attr :label_width, :string, default: "w-20", doc: "label width in the inline layout"

  attr :class, :string,
    default: nil,
    doc: "layout utilities for the list (margins, padding, background)"

  slot :item do
    attr :label, :string, required: true
    attr :class, :string, doc: "classes for the value"
    attr :label_class, :string, doc: "classes for the label"
    attr :row_class, :string, doc: "classes for the row (rows layout)"
    attr :title, :string, doc: "title on the row (rows layout)"
    attr :stacked, :boolean, doc: "label above the value under a rule (inline layout)"
  end

  slot :inner_block, doc: "extra rows after the items, such as `<.detail_row>`s"

  def alternera_detail_list(%{layout: "grid"} = assigns) do
    ~H"""
    <dl class={[
      "grid grid-cols-1 gap-x-4 gap-y-3",
      detail_list_cols(@cols),
      detail_list_size(@size),
      @class
    ]}>
      <div :for={item <- @item} class="sm:col-span-1">
        <dt class={["alternera-detail-label font-medium", detail_list_size(@size), item[:label_class]]}>
          {item.label}
        </dt>
        <dd class={["mt-1 alternera-detail-value", @size == "sm" && "text-sm", item[:class]]}>
          {render_slot(item)}
        </dd>
      </div>
      {render_slot(@inner_block)}
    </dl>
    """
  end

  def alternera_detail_list(%{layout: "rows"} = assigns) do
    ~H"""
    <dl class={[
      if(@size == "xs", do: "space-y-1", else: "space-y-2"),
      detail_list_size(@size),
      @class
    ]}>
      <.detail_row
        :for={item <- @item}
        label={item.label}
        class={item[:class]}
        label_class={item[:label_class]}
        row_class={item[:row_class]}
        title={item[:title]}
      >
        {render_slot(item)}
      </.detail_row>
      {render_slot(@inner_block)}
    </dl>
    """
  end

  def alternera_detail_list(%{layout: "inline"} = assigns) do
    ~H"""
    <dl class={["space-y-2", detail_list_size(@size), @class]}>
      <%= for item <- @item do %>
        <div :if={item[:stacked]} class="pt-2 border-t border-gray-200 dark:border-gray-600">
          <dt class={["alternera-detail-label mb-2", item[:label_class]]}>{item.label}</dt>
          <dd class={["alternera-detail-value", item[:class]]}>{render_slot(item)}</dd>
        </div>
        <div :if={!item[:stacked]} class="flex gap-4">
          <dt class={["alternera-detail-label shrink-0", @label_width, item[:label_class]]}>
            {item.label}
          </dt>
          <dd class={["alternera-detail-value", item[:class]]}>{render_slot(item)}</dd>
        </div>
      <% end %>
      {render_slot(@inner_block)}
    </dl>
    """
  end

  defp detail_list_cols(1), do: nil
  defp detail_list_cols(2), do: "sm:grid-cols-2"
  defp detail_list_cols(3), do: "sm:grid-cols-3"
  defp detail_list_cols(4), do: "grid-cols-2 sm:grid-cols-4"

  defp detail_list_size("sm"), do: "text-sm"
  defp detail_list_size("xs"), do: "text-xs"

  @doc """
  Renders one label-left, value-right row of a `<.alternera_detail_list
  layout="rows">`. The list renders its `<:item>`s through this; a caller
  puts it in the list's inner block directly when a helper component builds
  the rows.

  ## Examples

      <.alternera_detail_list layout="rows" size="xs">
        <.detail_row label="Avg" class="font-mono">{@avg} ms</.detail_row>
        <.detail_row
          label="Overhead"
          label_class="text-blue-600 dark:text-blue-400"
          row_class="pt-1 border-t border-gray-200 dark:border-gray-700"
        >
          {@overhead} ms
        </.detail_row>
      </.alternera_detail_list>
  """
  attr :label, :string, required: true
  attr :class, :any, default: nil, doc: "classes for the value"
  attr :label_class, :any, default: nil, doc: "classes for the label"
  attr :row_class, :any, default: nil, doc: "classes for the row"
  attr :title, :string, default: nil
  slot :inner_block, required: true

  def detail_row(assigns) do
    ~H"""
    <div class={["flex justify-between gap-4", @row_class]} title={@title}>
      <dt class={["alternera-detail-label", @label_class]}>{@label}</dt>
      <dd class={["alternera-detail-value", @class]}>{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  @doc """
  Renders a status badge with consistent styling and color variants.

  ## Examples

      <.alternera_badge color="green">Active</.alternera_badge>
      <.alternera_badge color="red">Disabled</.alternera_badge>
      <.alternera_badge color="blue" variant="pill">Confirmed</.alternera_badge>
      <.alternera_badge color="purple" variant="small">Admin</.alternera_badge>

  An `id` (or any other attribute) passes straight through, so a badge a test
  or a hook needs to address does not have to be hand-rolled back into a
  `<span>`:

      <.alternera_badge id={"user-status-\#{@user.id}"} color="green" title="Signed in">
        Active
      </.alternera_badge>
  """
  attr :color, :string,
    default: "gray",
    values: [
      "green",
      "red",
      "blue",
      "purple",
      "yellow",
      "gray",
      "indigo",
      "amber",
      "orange",
      "cyan",
      "sky",
      "emerald",
      "teal",
      "pink",
      "fuchsia"
    ],
    doc: "badge color variant: every `alternera-pill-<color>` in assets/css/app.css"

  attr :variant, :string,
    default: "default",
    values: ["default", "pill", "small"],
    doc: "badge style variant"

  attr :class, :string, default: nil, doc: "additional CSS classes"

  attr :rest, :global,
    include: ~w(title),
    doc: "arbitrary attributes (id, title, data-*) forwarded to the badge element"

  slot :inner_block, required: true

  # The markup is the UI kit's (`Alternera.UIKit.badge/1`), so a
  # package draws the same badge; the look is the `alternera-pill`
  # classes in assets/css/app.css, and every `color` value has its
  # `alternera-pill-<color>` there.
  def alternera_badge(assigns), do: Alternera.UIKit.badge(assigns)

  @doc """
  Renders a form input field with label, optional error display, and consistent styling.

  ## Examples

      <.alternera_input
        label="Email Address"
        type="email"
        name="user[email]"
        value={@user_form["email"]}
        required
      />

      <.alternera_input
        label="Description"
        type="textarea"
        name="item[description]"
        value={@form["description"]}
        rows={4}
        help="Brief description of the item"
      />

      <.alternera_input
        label="Password"
        type="password"
        name="user[password]"
        value=""
        error={@errors[:password]}
        required
      />
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: nil
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :readonly, :boolean, default: false
  attr :error, :string, default: nil
  attr :help, :string, default: nil, doc: "help text displayed below the input"
  attr :rows, :integer, default: 3, doc: "number of rows for textarea"
  attr :minlength, :integer, default: nil
  attr :maxlength, :integer, default: nil
  attr :min, :any, default: nil, doc: "minimum value for number inputs"
  attr :max, :any, default: nil, doc: "maximum value for number inputs"
  attr :class, :string, default: nil, doc: "additional CSS classes for the input"
  attr :rest, :global, include: ~w(pattern title autocomplete step)

  def alternera_input(assigns) do
    assigns = assign(assigns, :id, assigns.id || String.replace(assigns.name, ~r/\W/, "_"))

    ~H"""
    <div>
      <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
        <%= if @required do %>
          <span class="text-red-600 dark:text-red-300">*</span>
        <% end %>
      </label>

      <%= if @type == "textarea" do %>
        <textarea
          id={@id}
          name={@name}
          rows={@rows}
          placeholder={@placeholder}
          required={@required}
          disabled={@disabled}
          readonly={@readonly}
          minlength={@minlength}
          maxlength={@maxlength}
          class={["alternera-input w-full", @error && "alternera-input-error", @class]}
          {@rest}
        ><%= @value %></textarea>
      <% else %>
        <input
          type={@type}
          id={@id}
          name={@name}
          value={@value}
          placeholder={@placeholder}
          required={@required}
          disabled={@disabled}
          readonly={@readonly}
          minlength={@minlength}
          maxlength={@maxlength}
          min={@min}
          max={@max}
          class={["alternera-input w-full", @error && "alternera-input-error", @class]}
          {@rest}
        />
      <% end %>

      <%= if @help do %>
        <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
          {@help}
        </p>
      <% end %>

      <%= if @error do %>
        <p class="text-sm text-red-600 dark:text-red-400 mt-1">
          {@error}
        </p>
      <% end %>
    </div>
    """
  end

  @doc """
  Renders pagination controls with page numbers, prev/next buttons, and result info.

  Supports two patterns:
  1. Single event with page value (use `page_event` attribute)
  2. Separate events (use `prev_event`, `next_event`, `goto_event`)

  ## Examples

      # Single event pattern (most common)
      <.alternera_pagination
        current_page={@current_page}
        total_pages={@total_pages}
        total_count={@total_count}
        per_page={@per_page}
        page_event="page_change"
      />

      # Separate events pattern
      <.alternera_pagination
        current_page={@current_page}
        total_pages={@total_pages}
        total_count={@total_count}
        per_page={@per_page}
        prev_event="prev_page"
        next_event="next_page"
        goto_event="goto_page"
      />
  """
  attr :id, :string,
    default: nil,
    doc:
      "optional DOM id — give one to each control when a page renders more than one paginated table"

  attr :current_page, :integer, required: true
  attr :total_pages, :integer, default: nil
  attr :total_count, :integer, default: nil
  attr :per_page, :integer, default: 20
  attr :has_next_page, :boolean, default: nil

  attr :page_event, :string,
    default: nil,
    doc:
      "Single Phoenix event for all pagination actions (with phx-value-page). Takes precedence over separate events."

  attr :prev_event, :string,
    default: "prev_page",
    doc: "Phoenix event name for previous page (ignored if page_event is set)"

  attr :next_event, :string,
    default: "next_page",
    doc: "Phoenix event name for next page (ignored if page_event is set)"

  attr :goto_event, :string,
    default: "goto_page",
    doc: "Phoenix event name for going to specific page (ignored if page_event is set)"

  attr :displayed_count, :integer,
    default: nil,
    doc: "Number of results currently displayed (shown on the left)"

  attr :target, :any,
    default: nil,
    doc: "Target for phx-click events (e.g., @myself for LiveComponents)"

  def alternera_pagination(assigns) do
    # Determine if we're in sentinel mode (no total_count) or legacy mode
    sentinel_mode = is_nil(assigns.total_count)

    # Calculate event names and attributes based on pattern
    assigns =
      if assigns.page_event do
        assign(assigns,
          prev_event: assigns.page_event,
          prev_page: assigns.current_page - 1,
          next_event: assigns.page_event,
          next_page: assigns.current_page + 1,
          goto_event: assigns.page_event,
          use_page_value: true,
          sentinel_mode: sentinel_mode
        )
      else
        assign(assigns,
          use_page_value: false,
          sentinel_mode: sentinel_mode
        )
      end

    has_next =
      if assigns.sentinel_mode,
        do: assigns.has_next_page,
        else: assigns.current_page < (assigns.total_pages || 1)

    show =
      if assigns.sentinel_mode,
        do: assigns.current_page > 1 || assigns.has_next_page,
        else: (assigns.total_count || 0) > 0 && (assigns.total_pages || 1) > 1

    assigns = assign(assigns, has_next: has_next, show: show)

    ~H"""
    <div
      :if={@show}
      id={@id}
      data-palette-pagination
      class="mt-2 flex items-center justify-between text-sm text-gray-600 dark:text-gray-300 rounded-md px-3 py-2 dark:bg-gray-900"
    >
      <span :if={@displayed_count}>Showing {format_integer(@displayed_count)} results</span>
      <span :if={!@displayed_count && @total_count}>
        {format_integer(@total_count)} total ({format_integer(@per_page)} per page)
      </span>
      <span :if={!@displayed_count && !@total_count}></span>
      <div class="flex items-center gap-2">
        <button
          :if={@current_page > 1}
          type="button"
          phx-click={@prev_event}
          phx-target={@target}
          phx-value-page={if @use_page_value, do: @prev_page, else: nil}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          Previous
        </button>
        <span>Page {@current_page}</span>
        <button
          :if={@has_next}
          type="button"
          phx-click={@next_event}
          phx-target={@target}
          phx-value-page={if @use_page_value, do: @next_page, else: nil}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          Next
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a section card wrapper commonly used for form sections and content grouping.

  ## Examples

      <.alternera_section title="Personal Preferences">
        <.form for={@form} phx-submit="save">
          ...
        </.form>
      </.alternera_section>

      <.alternera_section title="Environments" description="Organize variables by environment.">
        <:action>
          <.alternera_button phx-click="add">Add</.alternera_button>
        </:action>
        ...content...
      </.alternera_section>
  """
  attr :title, :string, required: true, doc: "section title"
  attr :description, :string, default: nil, doc: "optional description below the title"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :padding, :string, default: "normal", values: ["normal", "compact", "none"]

  slot :inner_block, required: true, doc: "section content"
  slot :action, doc: "optional action buttons in the header"

  def alternera_section(assigns) do
    padding_class =
      case assigns.padding do
        "normal" -> "px-4 py-5 sm:p-6"
        "compact" -> "px-4 py-4"
        "none" -> ""
      end

    assigns = assign(assigns, :padding_class, padding_class)

    ~H"""
    <div
      data-palette-section={@title}
      class={[
        "alternera-card",
        @class
      ]}
    >
      <div class={@padding_class}>
        <%!-- The actions wrap under the title when the row is too narrow
             for both: a button label does not wrap (`alternera-btn`), so without
             this the description was squeezed to a word a line. --%>
        <div class={[
          @action != [] && "flex flex-wrap items-center justify-between gap-x-4 gap-y-2",
          "mb-4"
        ]}>
          <div class={@action != [] && "min-w-0 flex-1 basis-64"}>
            <h2 class="text-lg font-medium text-gray-900 dark:text-white">
              {@title}
            </h2>
            <p :if={@description} class="mt-1 text-sm text-gray-500 dark:text-gray-300">
              {@description}
            </p>
          </div>
          <div :if={@action != []}>
            {render_slot(@action)}
          </div>
        </div>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Renders a select dropdown with label and consistent styling.

  ## Examples

      <.alternera_select
        label="Timezone"
        name="timezone"
        value={@form[:timezone]}
        options={@timezone_options}
      />

      <.alternera_select
        label="Status"
        name="status"
        value="active"
        options={[{"All", ""}, {"Active", "active"}, {"Disabled", "disabled"}]}
        help="Filter by status"
      />
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "list of {value, label} tuples or just labels"
  attr :prompt, :string, default: nil, doc: "optional prompt as first option"
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :error, :string, default: nil
  attr :help, :string, default: nil, doc: "help text displayed below the select"
  attr :class, :string, default: nil, doc: "additional CSS classes for the select"
  attr :rest, :global

  def alternera_select(assigns) do
    assigns = assign(assigns, :id, assigns.id || String.replace(assigns.name, ~r/\W/, "_"))

    ~H"""
    <div>
      <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
        <span :if={@required} class="text-red-600 dark:text-red-300">*</span>
      </label>
      <select
        id={@id}
        name={@name}
        required={@required}
        disabled={@disabled}
        class={["alternera-input w-full", @error && "alternera-input-error", @class]}
        {@rest}
      >
        <option :if={@prompt} value="">{@prompt}</option>
        <%= for option <- @options do %>
          <% {opt_value, opt_label} = normalize_option(option) %>
          <option value={opt_value} selected={to_string(@value) == to_string(opt_value)}>
            {opt_label}
          </option>
        <% end %>
      </select>
      <p :if={@help} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {@help}
      </p>
      <p :if={@error} class="text-sm text-red-600 dark:text-red-400 mt-1">
        {@error}
      </p>
    </div>
    """
  end

  # Normalize option to {value, label} tuple
  defp normalize_option({value, label}), do: {value, label}
  defp normalize_option(label) when is_binary(label), do: {label, label}
  defp normalize_option(label), do: {label, label}

  @doc """
  Renders a checkbox with label and optional help text.

  ## Examples

      <.alternera_checkbox
        label="Auto-pause on expand"
        name="auto_pause"
        checked={@form[:auto_pause]}
      />

      <.alternera_checkbox
        label="Enable notifications"
        name="notifications"
        checked={true}
        help="Receive email notifications for important events"
      />

      <.alternera_checkbox
        label="Secret value"
        name="is_secret"
        checked={@is_secret}
        help="Encrypt this value in storage"
      >
        <.icon name="hero-key" class="w-4 h-4 inline mr-1" />
      </.alternera_checkbox>
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :checked, :boolean, default: false
  attr :value, :string, default: "true", doc: "value sent when checkbox is checked"
  attr :disabled, :boolean, default: false
  attr :help, :string, default: nil, doc: "help text displayed below the checkbox"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :rest, :global

  slot :inner_block, doc: "optional content to prepend to label (e.g., icon)"

  def alternera_checkbox(assigns) do
    assigns = assign(assigns, :id, assigns.id || String.replace(assigns.name, ~r/\W/, "_"))

    ~H"""
    <div class={@class}>
      <label class="flex items-center cursor-pointer">
        <input
          type="checkbox"
          id={@id}
          name={@name}
          value={@value}
          checked={@checked}
          disabled={@disabled}
          class="alternera-check"
          {@rest}
        />
        <span class="ml-2 text-sm font-medium text-gray-700 dark:text-gray-300">
          {render_slot(@inner_block)}
          {@label}
        </span>
      </label>
      <p :if={@help} class="text-xs text-gray-500 dark:text-gray-300 mt-1 ml-6">
        {@help}
      </p>
    </div>
    """
  end
end
