defmodule AlterneraWeb.WorkbenchLive do
  @moduledoc """
  The Workbench (a spike, `docs/design/WORKBENCH_DESIGN.md`, `AlterneraWeb.Workbench`):
  tabs above whatever page is showing, kept while the user moves between
  pages.

  ## Where it lives

  The root layout renders it with `live_render(@conn, …)` for a signed-in
  user on a page of the `:authenticated_routes` live_session, outside the
  page's own LiveView. It is a root LiveView of its own: a live navigation
  replaces only the page's LiveView (`replaceMain` in LiveView's client), so
  this one is not remounted and its process keeps the tabs. A navigation to
  another live_session is a full page load, which mounts it again; so is a
  reload. LiveView does not run the live_session's `on_mount` hooks on this
  view's connected mount (it is not mounted at the router), so the user is
  checked here (`on_mount/4` below).

  Because it is not marked sticky, a `push_navigate` from this process would
  stop it. It never navigates itself: the `Workbench` hook does, on the
  client (`Workbench.navigate/3`).

  ## State

  `AlterneraWeb.Workbench.Tabs`: the tabs, in up to four panes laid
  out as a tree of splits, each pane's selected key, the focused pane and
  whether it is minimised. Each pane's selected tab renders its item
  component (`Tabs.drawn/1`); the others keep their state here. Nothing is
  in the URL: the hook mirrors the keys, the panes and the splits' ratios
  (`Tabs.to_storage/1`) to sessionStorage under the user's id on every
  change, and hands them back on mount, when each tab is read again.

  ## After the assistant writes

  A turn of the user's assistant that wrote (`ConversationServer.user_topic/1`)
  reads again each tab of that tenant with no unsaved changes
  (`refresh_tabs/2`), so it shows the change; a flow tab follows the
  pipeline's saves on its own.

  ## Back and Forward

  Selecting a tab, or opening one (`with_history/2`), pushes
  `workbench:history` {from, to}: the hook marks the current history entry
  with what was on screen, the tab left or, when `from` is nil, the page
  (the Workbench empty or minimised), and adds one for the new tab at the
  same URL, so Back shows what the user came from. Back or Forward sends
  `history` with the entry's tab: a tab is selected and the Workbench
  shown, adding no entry; nil (an entry of the page, a navigation's
  included) minimises the Workbench, so the page shows. A tab closed
  since stays closed (no tab is ever opened or closed by it), and the
  reply tells the hook to step over its entry in the same direction.
  Every change after that (`workbench:persist`) marks the current entry
  again with what is on screen, the selected tab or, minimised or empty,
  the page: a Workbench minimised before a navigation away is minimised
  again on Back.

  ## Panes

  Split right or Split down (the focused pane with two tabs or more, fewer
  than four panes) moves the focused pane's selected tab into a new pane
  beside it or below it, so splits nest: right then down gives a column
  of two beside the first pane, and so on up to four. Each pane has its
  tab strip and its footer; split, the frame has no title and no close
  button of its own, and keeps the split buttons, Merge panes, Minimise
  and Close all in its top bar. Each split is drawn by `layout_node/1`
  with a divider of its own (`WorkbenchSplit` hook, one per split): a
  drag moves it in the browser and, when it ends, pushes `resize_split`
  with the split's path and ratio, which the tree keeps and the reload
  copy carries. The hook pushes `move_tab` when a tab is dropped (within
  its strip, or on another pane) and `focus_pane` when the user presses in
  a pane without the focus; a new tab opens in the focused pane, and
  Escape and the frame's cancel minimise the Workbench. A pane left with
  no tab goes, and its sibling takes their split's place. Every pane draws
  its selected tab, two of a kind too (two pipeline editors, a caller and
  the pipeline it calls): each item is told its pane (`pane`) and puts the
  pane's prefix before its DOM ids (`Workbench.dom_prefix/1`, `"p0-"` in
  the first pane, `"p1-"` and on in the others). A tab is open once, in one
  pane.

  A lone tab's frame is centred; from the second tab on it is pinned
  (`pinned?`, rendered as `alternera_modal`'s `pin` and as `data-pinned` on
  the hook's element, which is there while minimised too). The hook keeps
  the frame's top-left corner where the lone tab's was, also across a
  reload, until the Workbench is empty again.

  ## Items that ask before closing

  An item may ask before its tab closes (`Item.request_close/1`, the test
  editor with unsaved changes): the tab's ×, the frame's Close and
  Escape then select that tab and show the item's question
  instead, and the tab closes when the item says so
  (`{:workbench_close, key}`). Close all closes the tabs in order up to the
  first one that asks, which is selected with its question; the tabs after
  it stay open.

  Switching to another Workbench, or starting a new one, asks the same way,
  but only for a tab whose changes would go with it (`Item.keeps_draft?/1`,
  `loses_changes/1`): the first such tab is selected with its question, no
  tab closes, and the user switches again once it is answered. A tab whose
  changes are in a server draft goes without a word. A switch of tenant
  cannot be refused here (the page has moved already), so such tabs are set
  aside (`aside`, per tenant) and come back with the tenant. While there are
  any, open or aside, `#workbench-unsaved-guard` has the browser ask before
  a reload, and before the tenant switcher leaves the tenant.

  A request for a tab that is open selects it; what the request carries
  beside its key goes to the item first (`Item.reopen/2`: another preview
  exchange for an open pipeline editor).

  A flow tab's Review failures and Review updates open the pipeline test
  review (`PipelinesLive.TestReview`, rendered here under
  `TestReview.workbench_component_id/0`) as a dialog over the frame, in the
  tab's tenant (`open_test_review`). This view forwards the review's
  session messages and verdicts to it. Closed, it tells the flow tabs of
  the pipeline (`{:pipeline_test_review_closed, pipeline_id}`), which read
  their tests again.

  A message this view does not know is the items' (`Item.handle_info/3`).
  Two editors can be drawn at once, so their messages say whose they are:
  an editor in the Workbench sends `{:workbench_item, tab_key, message}`
  (its `host_tag`), which goes to that tab alone, and an editing session's
  `{:editing, session_key, message}` goes to the tab whose editor is in
  that session (`Item.editing_key/1`). Any other message is offered to the
  drawn tabs first, the focused pane's before the others', then to the
  rest. A tab that stops being drawn in its pane (another one selected,
  moved, closed, minimised, cleared) is told (`Item.deactivate/1`), so an
  editor's editing session is left while its draft stays.

  ## Tenant

  The page's tenant is per browser tab and lives in the page's URL
  (`?tenant_id=`, else the user's own), which this view never sees: the
  hook sends the URL after every navigation. A tab carries the tenant it
  opened in; a page that switches tenant clears the Workbench, but for the
  tabs set aside for their unsaved changes.

  ## Named Workbenches

  The Workbench shown is Scratch (`current` nil), whose tabs last as long
  as the browser tab, or a named one (`Alternera.Accounts.SavedWorkbench`
  through `Workbench.Saved`), whose tabs are saved after each change
  (`schedule_save/1`, `save_now/1`). The switcher (`Workbench.Switcher`)
  names, switches, renames and deletes; Scratch's tabs are kept aside
  (`scratch`) while a named one shows. A named Workbench is shown in one
  browser tab at a time (`Saved.hold/1`): choosing one another browser tab
  shows asks that tab to save and let go first (`Saved.take_over/1`,
  `handle_call({:workbench_release, id}, …)`), and it keeps its tabs as
  Scratch, Scratch's own kept tabs folded back in (`to_scratch/1`). A reload
  shows the named Workbench again only when no other browser tab shows it.
  With nothing stored, `init` shows the tenant's latest named Workbench no
  other browser tab shows, minimised, and so does a tenant switch after
  saving and letting go of the one shown.

  ## No Workbench

  The switcher's first row is No Workbench (`none?`): no tab is held and
  what is asked for opens as its page (`open_page/3`), the same requests as
  before, from a link, the server or an item. The tabs left are kept as on
  any switch: a named Workbench's in its row, Scratch's in `scratch`. A tab
  whose changes would be lost asks first (`ask_before_leaving/1`).
  The choice is the browser tab's, kept with the tabs in sessionStorage; the
  hook also keeps the user's last one in localStorage, for a new browser tab.

  A message sent to an item right after it was asked for
  (`Workbench.send_item/3`) waits here (`handoff`) for its page, which asks
  for it once mounted (`Workbench.take_handoff/2`).
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.NotificationHelpers

  alias Alternera.Assistant.ConversationServer
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias AlterneraWeb.Live.Hooks.SaveExecutionTestHook
  alias AlterneraWeb.LiveUserAuth
  alias AlterneraWeb.PipelinesLive.TestReview
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.Host
  alias AlterneraWeb.Workbench.Item
  alias AlterneraWeb.Workbench.PipelineFlowItem
  alias AlterneraWeb.Workbench.PipelineTestEditorItem
  alias AlterneraWeb.Workbench.Saved
  alias AlterneraWeb.Workbench.SearchItem
  alias AlterneraWeb.Workbench.Switcher
  alias AlterneraWeb.Workbench.Tabs

  # The pause after the last change of a named Workbench's tabs before they
  # are saved (`schedule_save/1`): a drag, a resize or a run of opens is
  # one write. A save that failed (and may pass) is tried again after
  # `@save_retry_ms`.
  @save_ms 500
  @save_retry_ms 5_000

  # The pause after a draft or tab change before the callers' previews
  # follow (`schedule_called_drafts/1`). The field typed in has its own
  # debounce before the change arrives (500 ms in a code editor), so a
  # caller's preview follows about a second after the last key. Tests set
  # it long and end the pause themselves (`:workbench_called_drafts_ms`).
  @called_drafts_ms Application.compile_env(:alternera, :workbench_called_drafts_ms, 500)

  # The item types the pause settles drafts for: the flow tabs' called
  # drafts, and the pipeline test tabs' owner drafts
  # (`PipelineTestEditorItem.sync_owner_drafts/2`).
  @draft_types [PipelineFlowItem, PipelineTestEditorItem]

  on_mount {AlterneraWeb.LiveSessionAuth, :default}
  on_mount {__MODULE__, :user}

  @doc """
  The Workbench's user check. A Workbench without a signed-in user renders
  nothing and does nothing; it never redirects, which would move the page it
  sits on. A user who must change their
  password first gets none either.
  """
  def on_mount(:user, _params, _session, socket) do
    user = socket.assigns[:current_user]

    active? = not is_nil(user) and Map.get(user, :must_change_password) != true

    {:cont, assign(socket, :active?, active?)}
  end

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:tabs, Tabs.new())
      |> assign(:page_url, nil)
      |> assign(:page_tenant_param, nil)
      |> assign(:page_tenant_id, nil)
      |> assign(:called_drafts_timer, nil)
      |> assign(:published_on_screen, nil)
      |> assign(:test_review, nil)
      |> assign(:mounted_at, System.system_time(:millisecond))
      # Named Workbenches (`Workbench.Saved`): the one shown (nil for
      # Scratch), Scratch's tabs kept while a named one shows, the switcher.
      |> assign(:current, nil)
      |> assign(:scratch, nil)
      # The tabs left in another tenant with changes only they hold, by
      # tenant: `%{workbench: id | nil, tabs: [tab]}` (`set_aside/2`).
      |> assign(:aside, %{})
      # The editing sessions this process holds open (`hold_new_drafts/1`).
      |> assign(:held_sessions, MapSet.new())
      # No Workbench is chosen: items open as pages. `handoff` is the item
      # last opened as one and what its page is to be told.
      |> assign(:none?, false)
      |> assign(:handoff, nil)
      |> assign(:saved_snapshot, nil)
      |> assign(:save_timer, nil)
      |> assign(:save_failed?, false)
      |> assign(:initialised?, false)
      |> assign(:switcher, nil)
      # An empty Workbench opened (its row in the switcher, or a switch or
      # New Workbench while the frame showed): its frame stays up with
      # nothing in it. Cleared once it has a tab (`change/2`, `restore/2`),
      # or minimised.
      |> assign(:empty_open?, false)
      |> assign(:switcher_anchor, nil)
      # The item the Workbench picked in the switcher opens, when an item's
      # page asked which (`ItemLink.open_in_workbench/1`), and where that
      # page then goes: `{key, behind}`.
      |> assign(:switcher_item, nil)
      |> assign(:saved_list, [])
      |> assign(:held, [])
      |> assign(:name_form, nil)

    socket =
      if socket.assigns.active? do
        user = socket.assigns.current_user

        if connected?(socket) do
          _ = Workbench.register(transport_pid(socket))
          Phoenix.PubSub.subscribe(Alternera.PubSub, "user_status:#{user.id}")
          # What the user's assistant turns change (`refresh_tabs/2`).
          Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.user_topic(user.id))
        end

        # The page's plain HTTP render shows no tab, so it reads no
        # memberships of its own.
        tenant_id = if connected?(socket), do: default_tenant(user)
        if connected?(socket), do: follow_pipelines(nil, tenant_id)

        socket
        |> assign(:default_user, user)
        |> put_page_tenant(tenant_id)
        |> assign(:timezone, Map.get(user, :timezone) || "UTC")
        # Save as test on an execution a Workbench tab draws: the Workbench
        # is a LiveView of its own, which the live_session's hooks skip.
        |> SaveExecutionTestHook.attach()
      else
        socket
      end

    {:ok, socket, layout: false}
  end

  @impl true
  def render(%{active?: false} = assigns) do
    ~H"""
    <div id="workbench-off" hidden></div>
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign(:selected, Tabs.selected(assigns.tabs))
      |> assign(:split?, Tabs.split?(assigns.tabs))
      |> assign(:can_split?, Tabs.can_split?(assigns.tabs))
      |> assign(:drawn, Tabs.drawn(assigns.tabs))
      |> assign(:frame_state, frame_state(assigns))
      |> assign(:unsaved_here?, loses_changes(assigns.tabs.tabs) != [])

    ~H"""
    <div
      id="workbench"
      phx-hook="Workbench"
      data-user-id={@current_user.id}
      data-own-tenant={@default_user.current_tenant_id}
      data-mounted-at={@mounted_at}
      data-pinned={to_string(@tabs.pinned?)}
      data-pin-at-top={to_string(Tabs.at_top?(@tabs))}
      data-split={@tabs.split && Atom.to_string(@tabs.split)}
      data-focused={@tabs.focused}
    >
      <%!-- What the header's Workbench button shows (workbench.js copies it
           there): the active Workbench's name and tab count, and whether
           the frame is open, minimised or empty and closed. --%>
      <span
        id="workbench-state"
        hidden
        data-state={@frame_state}
        data-none={to_string(@none?)}
        data-name={button_name(@none?, @current)}
        data-count={length(@tabs.tabs)}
      >{button_name(@none?, @current)} · {length(@tabs.tabs)}</span>

      <%!-- Changes only a tab holds, whether it is drawn or not: a reload
           loses them, and the tenant switcher puts them out of sight. --%>
      <div
        :if={@unsaved_here? or @aside != %{}}
        id="workbench-unsaved-guard"
        phx-hook="UnsavedGuard"
        data-reload-only
        data-tenant={@unsaved_here? && @page_tenant_id}
        data-tenant-message="Workbench tabs with unsaved changes stay behind in this tenant, and come back when you return to it. Switch tenant?"
        class="hidden"
      >
      </div>

      <.palette_entries
        :if={@initialised?}
        current={@current}
        none?={@none?}
        saved={@saved_list}
      />

      <Switcher.panel
        :if={@switcher}
        mode={@switcher}
        item?={@switcher_item != nil}
        anchor={@switcher_anchor}
        current={@current}
        none?={@none?}
        saved={@saved_list}
        held={@held}
        tab_count={length(@tabs.tabs)}
        tabs_shown?={@frame_state == "open"}
        scratch_count={if(@scratch, do: Saved.tab_count(@scratch), else: 0)}
        form={@name_form}
      />

      <%!-- An empty Workbench opened: the frame with the switcher and
           Minimise, and a word on how a tab gets here. --%>
      <.alternera_modal
        :if={is_nil(@selected) and @empty_open?}
        id="workbench-modal"
        title=""
        aria_label={"Workbench " <> Switcher.name(@current)}
        size="full"
        on_cancel={if(@switcher, do: nil, else: "minimise")}
        close_label="Minimise Workbench"
      >
        <:tab_bar>
          <nav
            aria-label="Workbench tabs"
            data-palette-section="Workbench"
            class="alternera-workbench-bar flex min-w-0 flex-wrap items-center gap-1"
          >
            <Switcher.name_button current={@current} open?={@switcher != nil} />
            <span class="flex-1"></span>
            <.bar_button
              id="workbench-minimise"
              phx-click="minimise"
              icon="hero-minus"
              label="Minimise"
              title="Minimise Workbench"
            />
          </nav>
        </:tab_bar>
        <:body>
          <div id="workbench-empty" class="py-16 text-center text-sm text-gray-600 dark:text-gray-300">
            <p class="font-medium text-gray-900 dark:text-gray-100">
              No tabs in {Switcher.name(@current)}
            </p>
            <p class="mt-1">
              Minimise the Workbench, then open a pipeline, test or exchange from a page:
              it opens here.
            </p>
          </div>
        </:body>
      </.alternera_modal>

      <%!-- Split in panes, the frame has no title and no close button of
           its own: each pane has its tab strip and its footer. --%>
      <.alternera_modal
        :if={@selected && !@tabs.minimised?}
        id="workbench-modal"
        title={if(@split? or own_heading?(@selected), do: "", else: Host.heading(@selected))}
        aria_label={if(@split?, do: "Workbench", else: Host.heading(@selected))}
        float_header={not @split? and own_heading?(@selected)}
        close_button={not @split?}
        body_class={@split? && "flex min-h-0 flex-1 overflow-hidden bg-white dark:bg-gray-800"}
        size="full"
        pin={@tabs.pinned?}
        on_cancel={if(@test_review || @switcher, do: nil, else: "minimise")}
        escape={not search_dialog?(@tabs, @drawn)}
        close_label="Minimise Workbench"
      >
        <:tab_bar>
          <nav
            aria-label="Workbench tabs"
            data-palette-section="Workbench"
            class="alternera-workbench-bar flex min-w-0 flex-wrap items-center gap-1"
          >
            <Switcher.name_button current={@current} open?={@switcher != nil} />
            <.tab_strip :if={not @split?} tabs={@tabs} pane={0} />
            <p
              :if={@split?}
              class="flex min-w-0 flex-1 items-center gap-1.5 text-xs font-medium text-gray-600 dark:text-gray-300"
            >
              <span class="truncate">
                {length(@tabs.tabs)} tabs in {length(@tabs.panes)} panes
              </span>
            </p>
            <%= if @can_split? do %>
              <.bar_button
                id="workbench-split-right"
                phx-click="split"
                phx-value-orientation="right"
                icon="hero-view-columns"
                label="Split right"
                title="Split right: move the focused pane's tab into a pane on its right"
              />
              <.bar_button
                id="workbench-split-down"
                phx-click="split"
                phx-value-orientation="down"
                icon="hero-view-columns"
                icon_class="rotate-90"
                label="Split down"
                title="Split down: move the focused pane's tab into a pane below it"
              />
            <% end %>
            <.bar_button
              :if={@split?}
              id="workbench-unsplit"
              phx-click="unsplit"
              icon="hero-arrows-pointing-in"
              label="Merge panes"
              title="Merge panes: put every tab back in one pane"
            />
            <.bar_button
              id="workbench-minimise"
              phx-click="minimise"
              icon="hero-minus"
              label="Minimise"
              title="Minimise Workbench"
            />
            <.bar_button
              id="workbench-close-all"
              phx-click="close_all"
              icon="hero-x-circle-mini"
              label="Close all"
              title="Close all tabs"
            />
          </nav>
        </:tab_bar>
        <:title_center :if={
          title_center?(@selected, @split?) and @selected.type.title_center?(@selected.state)
        }>
          {@selected.type.title_center(%{state: @selected.state})}
        </:title_center>
        <:body>
          <%= if @split? do %>
            <.layout_node
              node={@tabs.layout}
              path={[]}
              tabs={@tabs}
              drawn={@drawn}
              current_user={@current_user}
              timezone={@timezone}
              return_to={@page_url}
            />
          <% else %>
            <Host.body
              tab={@selected}
              pane={0}
              in_frame?={title_center?(@selected, false)}
              current_user={@current_user}
              timezone={@timezone}
              return_to={@page_url}
            />
          <% end %>
        </:body>
        <:actions :if={not @split?}>
          <Host.actions tab={@selected} pane={0} />
          <button
            :if={not item_closing?(@selected)}
            type="button"
            id="workbench-close"
            phx-click="close_selected"
            class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
          >
            Close
          </button>
        </:actions>
      </.alternera_modal>

      <%!-- A flow tab's Review failures and Review updates open the review
           here, over the Workbench (`open_test_review`), rather than on the
           Pipelines page. After the frame, so its dialog stacks above it;
           while it is open the frame takes no Escape
           (its `on_cancel` is nil), which would close the tab under it. --%>
      <.live_component
        module={TestReview}
        id={TestReview.workbench_component_id()}
        tenant_id={(@test_review && @test_review.tenant_id) || @page_tenant_id}
        current_user={@current_user}
      />
    </div>
    """
  end

  # What the panes beside a search show: its rows say which of them it is.
  # Other items are not told, so they are not drawn again for it.
  defp shown_beside(%{type: SearchItem, key: key}, drawn), do: List.delete(drawn, key)
  defp shown_beside(_tab, _drawn), do: []

  # What the sidebar's Workbench button says is chosen.
  defp button_name(true, _current), do: "No Workbench"
  defp button_name(false, nil), do: "Workbench"
  defp button_name(false, %{name: name}), do: name

  # A search on screen has a dialog open, which Escape closes alone.
  defp search_dialog?(tabs, drawn),
    do:
      Enum.any?(drawn, &match?(%{type: SearchItem, state: %{dialog?: true}}, Tabs.get(tabs, &1)))

  # A button of the Workbench's top bar: its icon, and its word where the bar
  # has the room (`alternera-bar-label`).
  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :icon_class, :string, default: nil
  attr :label, :string, required: true
  attr :title, :string, required: true
  attr :rest, :global

  defp bar_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      title={@title}
      class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0 gap-1"
      {@rest}
    >
      <.icon name={@icon} class={["size-3.5", @icon_class]} />
      <span class="alternera-bar-label">{@label}</span>
    </button>
    """
  end

  # The command palette's entries for the other Workbenches: one per named
  # Workbench, Scratch and No Workbench, each choosing it as its
  # row in the switcher does. The palette lists what is laid out on the
  # page, so they are laid out but clipped away (sr-only), hidden from
  # assistive tech and the tab order, like the layout's Docs entries; and
  # kept while the Workbench's frame covers the page (`data-palette-global`).
  attr :current, :map, default: nil
  attr :none?, :boolean, required: true
  attr :saved, :list, required: true

  defp palette_entries(assigns) do
    ~H"""
    <ul
      id="workbench-palette-entries"
      data-palette-section="Workbench"
      data-palette-global
      class="sr-only"
      aria-hidden="true"
    >
      <li :if={not @none?}>
        <button
          type="button"
          id="workbench-palette-switch-none"
          phx-click="switch"
          phx-value-id="none"
          tabindex="-1"
        >
          Switch Workbench: No Workbench
        </button>
      </li>
      <li :if={@current || @none?}>
        <button
          type="button"
          id="workbench-palette-switch-scratch"
          phx-click="switch"
          phx-value-id="scratch"
          tabindex="-1"
        >
          Switch Workbench: Scratch
        </button>
      </li>
      <li :for={saved <- @saved} :if={not current?(@current, saved)}>
        <button
          type="button"
          id={"workbench-palette-switch-#{saved.id}"}
          phx-click="switch"
          phx-value-id={saved.id}
          tabindex="-1"
        >
          Switch Workbench: {saved.name}
        </button>
      </li>
    </ul>
    """
  end

  defp current?(%{id: id}, %{id: id}), do: true
  defp current?(_current, _saved), do: false

  # A pane's tabs: one strip per pane, the first pane's is `workbench-tabs`.
  # Each tab is named by its place across the panes (`workbench-tab-<n>`)
  # and can be dragged within its strip or onto another pane's (the
  # Workbench hook pushes `move_tab`).
  attr :tabs, :map, required: true
  attr :pane, :integer, required: true

  defp tab_strip(assigns) do
    assigns =
      assigns
      |> assign(:entries, Tabs.pane_tabs(assigns.tabs, assigns.pane))
      |> assign(:pane_selected, Enum.at(assigns.tabs.panes, assigns.pane).selected)

    ~H"""
    <ol
      id={if(@pane == 0, do: "workbench-tabs", else: "workbench-tabs-#{@pane}")}
      data-workbench-strip={@pane}
      class="flex min-h-[1.75rem] min-w-0 flex-1 flex-wrap items-center gap-1 rounded"
    >
      <li
        :for={{tab, place} <- @entries}
        id={"workbench-tab-#{place}"}
        data-workbench-tab={tab.key}
        data-selected={to_string(tab.key == @pane_selected)}
        draggable="true"
        class={[
          "flex min-w-0 max-w-[16rem] cursor-grab items-center rounded border text-xs active:cursor-grabbing",
          if(tab.key == @pane_selected,
            do:
              "border-blue-300 bg-blue-50 text-blue-800 dark:border-blue-700 dark:bg-blue-900/30 dark:text-blue-200",
            else:
              "border-gray-200 bg-white text-gray-700 hover:bg-gray-50 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700"
          )
        ]}
      >
        <button
          type="button"
          id={"workbench-tab-#{place}-select"}
          phx-click="select"
          phx-value-key={tab.key}
          aria-current={if(tab.key == @pane_selected, do: "page")}
          title={Host.heading(tab)}
          class="min-w-0 truncate px-2 py-1 text-left font-medium"
        >
          {tab.title}
        </button>
        <button
          type="button"
          id={"workbench-tab-#{place}-close"}
          phx-click="close"
          phx-value-key={tab.key}
          aria-label={"Close #{tab.title}"}
          title={"Close #{tab.title}"}
          class="shrink-0 rounded px-1 py-1 text-gray-500 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100"
        >
          <.icon name="hero-x-mark" class="size-3.5" />
        </button>
      </li>
    </ol>
    """
  end

  # A node of the layout tree (`Tabs`): a pane, or a split of two nodes with
  # a divider between them. A split's ratio (its first child's share) is
  # `--alternera-wb-ratio` on its element, which the first child's wrapper reads;
  # the wrapper sets no ratio of its own, so a split nested inside reads
  # its own. The `WorkbenchSplit` hook on each split moves its divider and
  # pushes the new ratio with the split's path (`data-workbench-split`, the
  # children from the root, `""` for the root). The root keeps the ids
  # `workbench-panes` and `workbench-divider`; a nested split's ids carry
  # its path (`workbench-panes-1`, `workbench-divider-0-1`).
  attr :node, :any, required: true
  attr :path, :list, required: true
  attr :tabs, :map, required: true
  attr :drawn, :list, required: true
  attr :current_user, :any, required: true
  attr :timezone, :string, required: true
  attr :return_to, :string, default: nil

  defp layout_node(%{node: index} = assigns) when is_integer(index) do
    ~H"""
    <.pane
      tabs={@tabs}
      index={@node}
      drawn={@drawn}
      current_user={@current_user}
      timezone={@timezone}
      return_to={@return_to}
    />
    """
  end

  defp layout_node(%{node: {orientation, ratio, [first, second]}} = assigns) do
    path = Enum.join(assigns.path, "-")

    assigns =
      assign(assigns,
        down?: orientation == :down,
        orientation: Atom.to_string(orientation),
        ratio: ratio,
        first: first,
        second: second,
        path_value: path,
        suffix: if(path == "", do: "", else: "-" <> path)
      )

    ~H"""
    <div
      id={"workbench-panes" <> @suffix}
      phx-hook="WorkbenchSplit"
      data-workbench-split={@path_value}
      data-split={@orientation}
      data-ratio={@ratio}
      style={"--alternera-wb-ratio: #{@ratio}"}
      class={[
        "flex min-h-0 min-w-0 flex-1",
        if(@down?, do: "flex-col", else: "flex-row")
      ]}
    >
      <div
        class="flex min-h-0 min-w-0"
        style="flex: 0 0 calc(var(--alternera-wb-ratio, 0.5) * 100% - 3px)"
      >
        <.layout_node
          node={@first}
          path={@path ++ [0]}
          tabs={@tabs}
          drawn={@drawn}
          current_user={@current_user}
          timezone={@timezone}
          return_to={@return_to}
        />
      </div>
      <div
        id={"workbench-divider" <> @suffix}
        role="separator"
        tabindex="0"
        aria-orientation={if(@down?, do: "horizontal", else: "vertical")}
        aria-label="Resize the panes (double-click: half and half)"
        aria-valuemin="15"
        aria-valuemax="85"
        aria-valuenow={round(@ratio * 100)}
        title="Drag to resize; double-click for half and half"
        data-workbench-divider
        class={[
          "group relative shrink-0 bg-gray-200 hover:bg-blue-400 focus-visible:bg-blue-500 focus:outline-none dark:bg-gray-700 dark:hover:bg-blue-500",
          if(@down?, do: "h-1.5 w-full cursor-row-resize", else: "h-full w-1.5 cursor-col-resize")
        ]}
      >
      </div>
      <div class="flex min-h-0 min-w-0" style="flex: 1 1 0%">
        <.layout_node
          node={@second}
          path={@path ++ [1]}
          tabs={@tabs}
          drawn={@drawn}
          current_user={@current_user}
          timezone={@timezone}
          return_to={@return_to}
        />
      </div>
    </div>
    """
  end

  # One of the panes: its tab strip, its selected tab's item, drawn with the
  # pane's DOM-id prefix (`Workbench.dom_prefix/1`), and its footer. The
  # focused pane's strip has a coloured top edge and a white ground; the
  # others' are grey (`data-focused`, also for the hook).
  attr :tabs, :map, required: true
  attr :index, :integer, required: true
  attr :drawn, :list, required: true
  attr :current_user, :any, required: true
  attr :timezone, :string, required: true
  attr :return_to, :string, default: nil

  defp pane(assigns) do
    pane = Enum.at(assigns.tabs.panes, assigns.index)
    tab = Tabs.get(assigns.tabs, pane.selected)

    assigns =
      assigns
      |> assign(:tab, tab)
      |> assign(:focused?, assigns.tabs.focused == assigns.index)
      |> assign(:drawn?, tab != nil and tab.key in assigns.drawn)

    ~H"""
    <section
      id={"workbench-pane-#{@index}"}
      data-workbench-pane={@index}
      data-focused={to_string(@focused?)}
      aria-label={"Workbench pane #{@index + 1}" <> if(@focused?, do: " (focused)", else: "")}
      data-palette-section={@tab && Host.heading(@tab)}
      data-palette-prefix={@tab && Host.heading(@tab)}
      class="flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden"
    >
      <div class={[
        "shrink-0 border-b border-t-2 px-3 py-1.5",
        if(@focused?,
          do:
            "border-b-gray-200 border-t-blue-500 bg-white dark:border-b-gray-700 dark:border-t-blue-400 dark:bg-gray-800",
          else:
            "border-b-gray-200 border-t-transparent bg-gray-50 dark:border-b-gray-700 dark:bg-gray-900/40"
        )
      ]}>
        <.tab_strip tabs={@tabs} pane={@index} />
      </div>
      <div
        id={"workbench-pane-#{@index}-body"}
        data-workbench-scroll
        class="min-h-0 flex-1 overflow-auto px-4 pb-4 pt-3 text-left"
      >
        <Host.body
          :if={@drawn?}
          tab={@tab}
          pane={@index}
          shown={shown_beside(@tab, @drawn)}
          current_user={@current_user}
          timezone={@timezone}
          return_to={@return_to}
        />
      </div>
      <div
        :if={@drawn?}
        id={"workbench-pane-#{@index}-actions"}
        class="flex shrink-0 flex-row-reverse flex-wrap items-center gap-2 border-t border-gray-200 bg-white px-3 py-2 dark:border-gray-700 dark:bg-gray-800"
      >
        <Host.actions tab={@tab} pane={@index} />
        <button
          :if={not item_closing?(@tab)}
          type="button"
          id={"workbench-pane-#{@index}-close"}
          phx-click="close"
          phx-value-key={@tab.key}
          class="alternera-btn alternera-btn-secondary"
        >
          Close
        </button>
      </div>
    </section>
    """
  end

  # ---- From the hook --------------------------------------------------------

  # The hook's first word after mounting: the page's URL and what this
  # browser tab kept of the tabs before a reload (nil when nothing). The
  # tabs of another tenant than the page's are dropped; the rest are read
  # again, and a tab that no longer opens is dropped with its reason logged.
  # A tab opened before this word (a deep link the page sent through the
  # registry) is kept after them and stays selected, rather than replacing
  # what was stored.
  #
  # The copy names the Workbench it was of (`workbench`, nil for Scratch)
  # and keeps Scratch's tabs while a named one showed (`scratch`): this
  # browser tab shows that named Workbench again, unless it was deleted.
  # With no copy (a new browser tab, a new sign-in), the tenant's latest
  # named Workbench no other browser tab shows comes back minimised.
  @impl true
  def handle_event("init", params, %{assigns: %{active?: true}} = socket) do
    socket = put_page(socket, params["url"])
    stored = params["stored"]
    socket = assign(socket, :none?, params["none"] == true)

    socket =
      if is_map(stored) and not socket.assigns.none?,
        do: socket |> put_stored_scratch(stored["scratch"]) |> restore(stored),
        else: put_stored_scratch(socket, stored["scratch"])

    socket =
      case stored do
        _any when socket.assigns.none? -> socket
        %{"workbench" => %{"id" => id}} when is_binary(id) -> show_stored(socket, id)
        nil -> if Tabs.empty?(socket.assigns.tabs), do: attach_latest(socket), else: socket
        _scratch -> socket
      end

    {:noreply, socket |> assign(:initialised?, true) |> refresh_saved_list() |> persist()}
  end

  # ---- Named Workbenches -----------------------------------------------------

  # The header's Workbench button or the frame's name button (the hook).
  # `left` and `top` place the panel under the button pressed (pixels from
  # the window's corner); without them it opens under the header's right.
  # `item` is from an item page's Open in Workbench: the row picked opens it.
  def handle_event("toggle_switcher", params, %{assigns: %{active?: true}} = socket) do
    item = if is_binary(params["item"]), do: {params["item"], params["behind"]}

    if socket.assigns.switcher && socket.assigns.switcher_item == item,
      do: {:noreply, close_switcher(socket)},
      else:
        {:noreply,
         socket |> open_switcher(switcher_anchor(params)) |> assign(:switcher_item, item)}
  end

  def handle_event("close_switcher", _params, socket),
    do: {:noreply, close_switcher(socket)}

  # The name form's Cancel: back to the list.
  def handle_event("switcher_menu", _params, socket),
    do: {:noreply, socket |> assign(:switcher, :menu) |> assign(:name_form, nil)}

  def handle_event("name_form", %{"kind" => kind}, socket)
      when kind in ["name", "new", "rename"] do
    name =
      if kind == "rename" and socket.assigns.current, do: socket.assigns.current.name, else: ""

    {:noreply,
     socket
     |> assign(:switcher, {:form, String.to_existing_atom(kind)})
     |> assign(:name_form, to_form(%{"name" => name}, as: :workbench))}
  end

  def handle_event("validate_name", %{"workbench" => params}, socket),
    do: {:noreply, assign(socket, :name_form, to_form(params, as: :workbench))}

  def handle_event(
        "save_name",
        %{"kind" => kind, "workbench" => %{"name" => name} = params},
        %{assigns: %{active?: true}} = socket
      )
      when kind in ["name", "new", "rename"] do
    shown? = frame_shown?(socket.assigns)
    item = socket.assigns.switcher_item
    asking = if kind == "new", do: ask_before_leaving(socket), else: :leave

    case with(:leave <- asking, do: save_name(socket, String.to_existing_atom(kind), name)) do
      {:ask, socket} ->
        {:noreply, close_switcher(socket)}

      {:ok, socket} ->
        socket = socket |> close_switcher() |> refresh_saved_list()
        empty_open? = shown? and Tabs.empty?(socket.assigns.tabs)
        {:noreply, socket |> assign(:empty_open?, empty_open?) |> open_picked(item)}

      {:error, message} ->
        form = to_form(params, as: :workbench, errors: [name: {message, []}])
        {:noreply, assign(socket, :name_form, form)}
    end
  end

  # A row of the switcher: Scratch (`"scratch"`) or a named Workbench. The
  # one shown leaves first: a named one is saved and let go, Scratch's tabs
  # are kept here. Its tabs close and the other's open in their place,
  # unless one holds changes no draft keeps: that one asks, and the switch
  # does not happen (`ask_before_leaving/1`).
  #
  # A row's click makes that Workbench the active one and opens it (an
  # empty one in its empty frame). Its tick (`"activate" => "true"`) only
  # makes it the active one: the frame stays as it was, open (showing the
  # chosen one) or minimised, so what is opened next lands there.
  #
  # Picked for an item's page (`switcher_item`), it opens that item.
  def handle_event(
        "switch",
        %{"id" => target},
        %{assigns: %{active?: true, switcher_item: {_key, _behind} = item}} = socket
      )
      when target != "none",
      do: {:noreply, socket |> close_switcher() |> switch_to(target, true) |> open_picked(item)}

  def handle_event("switch", %{"id" => target} = params, %{assigns: %{active?: true}} = socket) do
    activate? = params["activate"] == "true"
    minimised? = activate? and not frame_shown?(socket.assigns)
    socket = close_switcher(socket)

    cond do
      target != current_target(socket.assigns) ->
        {:noreply, switch_to(socket, target, minimised?)}

      activate? or target == "none" ->
        {:noreply, socket}

      true ->
        {:noreply, open_frame(socket)}
    end
  end

  # Deletes the named Workbench shown; its tabs stay open, in Scratch.
  def handle_event("delete_workbench", _params, %{assigns: %{current: %{} = current}} = socket) do
    case Saved.delete(socket.assigns.current_user, current.record) do
      :ok ->
        {:noreply,
         socket
         |> close_switcher()
         |> to_scratch()
         |> refresh_saved_list()
         |> notify_info("Deleted the Workbench #{current.name}. Its tabs stay open, in Scratch.")}

      {:error, _error} ->
        {:noreply, notify_error(socket, "Could not delete the Workbench #{current.name}")}
    end
  end

  # The page moved (a live navigation or patch). A switch of tenant clears
  # the Workbench: its tabs were read in the tenant the page left.
  def handle_event("page", %{"url" => url}, %{assigns: %{active?: true}} = socket) do
    {:noreply, put_page(socket, url)}
  end

  # A link's item (`Components.ItemLink`), in the page's tenant.
  def handle_event(
        "open",
        %{"item" => key, "behind" => behind},
        %{assigns: %{active?: true, none?: false}} = socket
      ),
      do: {:noreply, open_from_page(socket, key, behind)}

  def handle_event("open", %{"item" => key}, %{assigns: %{active?: true}} = socket) do
    {:noreply, open_requested(socket, key, socket.assigns.page_tenant_id)}
  end

  def handle_event("select", %{"key" => key}, socket),
    do: {:noreply, with_history(socket, &change(&1, fn tabs -> Tabs.select(tabs, key) end))}

  # Back or Forward reached an entry `with_history/2` made: its tab is
  # selected again (and the Workbench shown), with no entry of its own. A
  # tab closed since stays closed (Back never opens or closes a tab): the
  # reply says so, and the hook steps over its entry. An entry with no tab
  # is the page's (a navigation, or the page before a tab showed): the
  # Workbench minimises, so the page shows.
  def handle_event("history", %{"key" => nil}, %{assigns: %{active?: true}} = socket),
    do: {:reply, %{closed: false}, change(socket, &Tabs.minimise/1)}

  def handle_event("history", %{"key" => key}, %{assigns: %{active?: true}} = socket)
      when is_binary(key) do
    if Tabs.open?(socket.assigns.tabs, key) do
      {:reply, %{closed: false}, change(socket, &(&1 |> Tabs.select(key) |> Tabs.restore()))}
    else
      Logger.debug("[Workbench] Back or Forward to #{inspect(key)}, which is closed")
      {:reply, %{closed: true}, socket}
    end
  end

  def handle_event("close", %{"key" => key}, socket),
    do: {:noreply, request_close(socket, key)}

  # A tab's Close button: the selected tab closes (or its item asks
  # first). The frame's Escape and × minimise the Workbench instead; no
  # modal's backdrop does anything.
  def handle_event("close_selected", _params, socket) do
    case socket.assigns.tabs.selected do
      nil -> {:noreply, socket}
      key -> {:noreply, request_close(socket, key)}
    end
  end

  # Every tab closes, in order, up to the first whose item asks; that one is
  # selected with its question, and it and the tabs after it stay open.
  def handle_event("close_all", _params, socket) do
    tabs = socket.assigns.tabs.tabs

    asking =
      Enum.find_value(tabs, fn tab ->
        case ask_close(tab) do
          :close -> nil
          {:ask, state} -> {tab.key, state}
        end
      end)

    case asking do
      nil ->
        {:noreply, change(socket, &Tabs.close_all/1)}

      {key, state} ->
        before = Enum.take_while(tabs, &(&1.key != key))

        socket =
          socket
          |> assign(:tabs, Tabs.put_state(socket.assigns.tabs, key, state))
          |> change(fn tabs ->
            before
            |> Enum.reduce(tabs, &Tabs.close(&2, &1.key))
            |> Tabs.select(key)
            |> Tabs.restore()
          end)

        {:noreply, socket}
    end
  end

  def handle_event("minimise", _params, socket), do: {:noreply, minimise(socket)}

  def handle_event("restore", _params, socket),
    do: {:noreply, change(socket, &Tabs.restore/1)}

  # Split right or down: the focused pane's selected tab moves into a new
  # pane beside it or below it.
  def handle_event("split", %{"orientation" => orientation}, socket)
      when orientation in ["right", "down"] do
    split = Tabs.parse_split(orientation)
    {:noreply, change(socket, &Tabs.split(&1, split))}
  end

  def handle_event("unsplit", _params, socket),
    do: {:noreply, change(socket, &Tabs.unsplit/1)}

  # A divider let go (the WorkbenchSplit hook): the split at `path` (its
  # children from the root, `"0-1"`, `""` for the root) keeps `ratio`.
  def handle_event("resize_split", %{"path" => path, "ratio" => ratio}, socket)
      when is_binary(path) and is_number(ratio) do
    case parse_path(path) do
      {:ok, steps} ->
        {:noreply,
         socket |> assign(:tabs, Tabs.resize(socket.assigns.tabs, steps, ratio)) |> persist()}

      :error ->
        Logger.warning("[Workbench] Ignoring a resize of split #{inspect(path)}: not a path")
        {:noreply, socket}
    end
  end

  # A tab dropped by the hook: within its pane (a reorder) or onto another
  # pane, at `index` among that pane's tabs without it.
  def handle_event("move_tab", %{"key" => key, "pane" => pane, "index" => index}, socket) do
    with {pane, index} when is_integer(pane) and is_integer(index) <-
           {to_int(pane), to_int(index)},
         true <- Tabs.open?(socket.assigns.tabs, key) do
      {:noreply, change(socket, &Tabs.move_tab(&1, key, pane, index))}
    else
      _not_a_move ->
        Logger.warning(
          "[Workbench] Ignoring a move of #{inspect(key)} to pane #{inspect(pane)} at " <>
            "#{inspect(index)}: no such tab or place"
        )

        {:noreply, socket}
    end
  end

  # The user worked in a pane (the hook, on a pointer press in it): it takes
  # the focus, so a new tab, Close and Escape act there.
  def handle_event("focus_pane", %{"pane" => pane}, socket) do
    case to_int(pane) do
      index when is_integer(index) and index != socket.assigns.tabs.focused ->
        {:noreply, change(socket, &Tabs.focus(&1, index))}

      index when is_integer(index) ->
        {:noreply, socket}

      nil ->
        Logger.warning("[Workbench] Ignoring a focus on pane #{inspect(pane)}: not a pane")
        {:noreply, socket}
    end
  end

  # A flow tab's Review failures (`mode` "failures", `tests` the ids the
  # flow saw fail, comma-separated) or Review updates ("updates"), in the
  # tab's tenant. `TestReview` checks the role and reads the queue.
  def handle_event(
        "open_test_review",
        %{"pipeline" => pipeline_id, "tenant" => tenant_id, "mode" => mode} = params,
        %{assigns: %{active?: true}} = socket
      )
      when mode in ["failures", "updates"] do
    with {:ok, _} <- Ecto.UUID.cast(pipeline_id),
         {:ok, _} <- Ecto.UUID.cast(tenant_id) do
      scope = review_scope(pipeline_id, params["tests"])
      id = TestReview.workbench_component_id()

      if mode == "updates",
        do: TestReview.open_updates(scope, id),
        else: TestReview.open(scope, id)

      {:noreply, assign(socket, :test_review, %{tenant_id: tenant_id, pipeline_id: pipeline_id})}
    else
      :error ->
        Logger.warning("[Workbench] Ignoring a test review of #{inspect(params)}: not ids")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[Workbench] Ignoring #{inspect(event)} (#{inspect(params)}) " <>
        if(socket.assigns.active?, do: "", else: "on an inactive Workbench")
    )

    {:noreply, socket}
  end

  # ---- From the page and the items -----------------------------------------

  # `Workbench.open/2` from a LiveView of the page, in the page's tenant.
  @impl true
  def handle_info(
        {:workbench_open, key, tenant_id},
        %{assigns: %{active?: true, none?: true}} = socket
      ),
      do: {:noreply, open_page(socket, key, tenant_id || socket.assigns.page_tenant_id)}

  def handle_info({:workbench_open, key, tenant_id}, %{assigns: %{active?: true}} = socket) do
    socket =
      if tenant_id && tenant_id != socket.assigns.page_tenant_id,
        do: switch_tenant(socket, tenant_id, attach: false),
        else: socket

    {:noreply, with_history(socket, &open_item(&1, key, socket.assigns.page_tenant_id))}
  end

  # What the item just opened as a page is to be told, and its page asking.
  def handle_info(
        {:workbench_item, key, message},
        %{assigns: %{none?: true, handoff: {key, waiting}}} = socket
      ),
      do: {:noreply, assign(socket, :handoff, {key, [message | waiting]})}

  def handle_info({:workbench_handoff, key, page}, socket) do
    case socket.assigns.handoff do
      {^key, waiting} ->
        for message <- Enum.reverse(waiting), do: send(page, {:workbench_item, key, message})
        {:noreply, assign(socket, :handoff, nil)}

      _another_or_none ->
        {:noreply, socket}
    end
  end

  # The selected item's component changed its state (a member opened).
  def handle_info({:workbench_item_state, key, state}, socket),
    do: {:noreply, assign(socket, :tabs, Tabs.put_state(socket.assigns.tabs, key, state))}

  # An item closes its own tab: its question was answered with a close.
  def handle_info({:workbench_close, key}, socket),
    do: {:noreply, change(socket, &Tabs.close(&1, key))}

  # The pause after the last draft change or tab change is over: each
  # pipeline tab's preview gets the drafts of the pipelines it calls that
  # are open beside it (`PipelineFlowItem.sync_called_drafts/2`).
  def handle_info(:workbench_called_drafts, socket) do
    tabs = socket.assigns.tabs

    drawn = Tabs.drawn(tabs)

    tabs =
      PipelineFlowItem.sync_called_drafts(tabs.tabs, drawn)
      |> Kernel.++(PipelineTestEditorItem.sync_owner_drafts(tabs.tabs, drawn))
      |> Enum.reduce(tabs, fn {key, state}, tabs -> Tabs.put_state(tabs, key, state) end)

    {:noreply, socket |> assign(:called_drafts_timer, nil) |> assign(:tabs, tabs)}
  end

  # The test review (`TestReview`) closed: the frame takes Escape again,
  # and the flow tabs of its pipeline read their tests again and run them
  # (`PipelineFlowItem`), as a verdict may have changed them.
  def handle_info({:pipeline_test_review_closed}, socket) do
    case socket.assigns.test_review do
      %{pipeline_id: pipeline_id} ->
        {:ok, socket} =
          route_to_items(
            assign(socket, :test_review, nil),
            {:pipeline_test_review_closed, pipeline_id}
          )

        {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  # The test review's shared session (`Review.Session`, joined with this
  # process) and the verdicts it follows (`"tenant:<id>:tests"`).
  def handle_info({:review, tenant_id, message}, socket) when is_binary(tenant_id) do
    TestReview.review_message(message, TestReview.workbench_component_id())
    {:noreply, socket}
  end

  def handle_info({:review_decided, event}, socket) do
    TestReview.review_decided(event, TestReview.workbench_component_id())
    {:noreply, socket}
  end

  # An item moved the page behind to one of its dialogs (`Workbench.navigate/3`).
  def handle_info(:workbench_minimise, socket),
    do: {:noreply, change(socket, &Tabs.minimise/1)}

  # The pause after the last change of a named Workbench's tabs is over.
  def handle_info(:workbench_save, socket),
    do: {:noreply, socket |> assign(:save_timer, nil) |> save_now()}

  # The account was disabled or its sessions revoked: the page goes to
  # sign-in (LiveUserAuth) and nothing of the Workbench may survive it.
  def handle_info(message, socket) when message in [:user_disabled, :sessions_revoked] do
    Logger.info("[Workbench] #{message} for the signed-in user; clearing the Workbench")

    {:noreply,
     socket
     |> detach_current()
     |> assign(:scratch, nil)
     |> assign(:aside, %{})
     |> change(&Tabs.close_all/1)
     |> push_event("workbench:clear", %{})}
  end

  def handle_info({:workbench_open, key, _tenant_id}, socket) do
    Logger.warning("[Workbench] Ignoring an open of #{inspect(key)} on an inactive Workbench")
    {:noreply, socket}
  end

  def handle_info({:assistant_wrote, tenant_id}, socket),
    do: {:noreply, refresh_tabs(socket, tenant_id)}

  # Anything else is the items' (`Item.handle_info/3`).
  def handle_info(message, socket) do
    case route_to_items(socket, message) do
      {:ok, socket} ->
        {:noreply, socket}

      :unhandled ->
        Logger.debug("[Workbench] No tab takes #{inspect(message, limit: 20)}")
        {:noreply, socket}
    end
  end

  # Another browser tab chose the named Workbench this one shows
  # (`Saved.take_over/1`, which waits for the reply): its last change is
  # saved first, then the other tab saves it from now on, and the tabs here
  # stay open, in Scratch.
  @impl true
  def handle_call({:workbench_release, id}, _from, socket) do
    case socket.assigns.current do
      %{id: ^id, name: name} ->
        Logger.info("[Workbench] Saved Workbench #{id} was chosen in another browser tab")

        socket =
          socket
          |> save_now()
          |> close_switcher()
          |> then(&if(&1.assigns.current, do: to_scratch(&1), else: &1))
          |> notify_info(
            "The Workbench #{name} is open in another browser tab now. " <>
              "These tabs stay here, in Scratch."
          )

        {:reply, :ok, socket}

      _other ->
        {:reply, :ok, socket}
    end
  end

  # ---- Helpers ---------------------------------------------------------------

  # The tests the flow saw fail, when it names them, else the pipeline's.
  defp review_scope(pipeline_id, tests) when is_binary(tests) and tests != "" do
    ids =
      tests |> String.split(",", trim: true) |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))

    {:tests, pipeline_id, ids}
  end

  defp review_scope(pipeline_id, _tests), do: {:pipeline, pipeline_id}

  defp change(socket, fun) do
    before = socket.assigns.tabs

    after_change = before |> fun.() |> deactivate_left(before)

    socket
    |> assign(:tabs, after_change)
    |> assign(:empty_open?, socket.assigns.empty_open? and Tabs.empty?(after_change))
    |> persist()
    |> schedule_called_drafts()
  end

  # The callers' previews follow a called pipeline's draft, or its tab
  # closing, after a pause (`@called_drafts_ms`, restarted by each change),
  # so typing in the called pipeline re-runs them once it pauses rather
  # than on every key. Nothing to settle without a pipeline tab.
  defp schedule_called_drafts(socket) do
    if Enum.any?(socket.assigns.tabs.tabs, &(&1.type in @draft_types)) do
      if socket.assigns.called_drafts_timer,
        do: Process.cancel_timer(socket.assigns.called_drafts_timer)

      timer = Process.send_after(self(), :workbench_called_drafts, @called_drafts_ms)
      assign(socket, :called_drafts_timer, timer)
    else
      socket
    end
  end

  defp deactivate(module, tab, tabs) do
    cond do
      implements?(module, :deactivate, 2) -> {:ok, module.deactivate(tab, tabs.tabs)}
      implements?(module, :deactivate, 1) -> {:ok, module.deactivate(tab)}
      true -> :none
    end
  end

  # Each tab drawn before a change (in any pane), when the change stops
  # drawing it, lets go of what its component held (`Item.deactivate/1`).
  defp deactivate_left(tabs, before) do
    drawn = Tabs.drawn(tabs)

    before
    |> Tabs.drawn()
    |> Enum.reject(&(&1 in drawn))
    |> Enum.reduce(tabs, fn left, tabs ->
      with %{type: module} = tab <- Tabs.get(before, left),
           {:ok, state} <- deactivate(module, tab, tabs) do
        if Tabs.open?(tabs, left), do: Tabs.put_state(tabs, left, state), else: tabs
      else
        _nothing_to_let_go -> tabs
      end
    end)
  end

  defp to_int(value) when is_integer(value), do: value

  defp to_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _not_an_int -> nil
    end
  end

  defp to_int(_value), do: nil

  # A split's path as the hook sends it: `""`, `"1"`, `"0-1"`.
  defp parse_path(""), do: {:ok, []}

  defp parse_path(path) do
    steps = String.split(path, "-")

    if Enum.all?(steps, &(&1 in ["0", "1"])),
      do: {:ok, Enum.map(steps, &String.to_integer/1)},
      else: :error
  end

  # Closes `key`, unless its item asks first: then the tab is selected (and
  # the Workbench shown) with the item's question.
  defp request_close(socket, key) do
    case Tabs.get(socket.assigns.tabs, key) do
      nil ->
        socket

      tab ->
        case ask_close(tab) do
          :close ->
            change(socket, &Tabs.close(&1, key))

          {:ask, state} ->
            socket
            |> assign(:tabs, Tabs.put_state(socket.assigns.tabs, key, state))
            |> change(&(&1 |> Tabs.select(key) |> Tabs.restore()))
        end
    end
  end

  defp ask_close(%{type: module} = tab) do
    if implements?(module, :request_close, 1), do: module.request_close(tab), else: :close
  end

  # The tabs that would ask before closing and whose changes no server draft
  # keeps (`Item.keeps_draft?/1`), each with its asking state.
  defp loses_changes(tabs) do
    Enum.flat_map(tabs, fn tab ->
      with {:ask, state} <- ask_close(tab),
           false <- Host.keeps_draft?(tab) do
        [{tab, state}]
      else
        _nothing_lost -> []
      end
    end)
  end

  # Before the Workbench shown makes way for another: `:leave`, or the first
  # tab that would lose its changes selected with its question.
  defp ask_before_leaving(socket) do
    case loses_changes(socket.assigns.tabs.tabs) do
      [] ->
        :leave

      [{%{key: key, title: title}, state} | _rest] ->
        {:ask,
         socket
         |> assign(:tabs, Tabs.put_state(socket.assigns.tabs, key, state))
         |> change(&(&1 |> Tabs.select(key) |> Tabs.restore()))
         |> notify_info("#{title} has unsaved changes. Save or discard them, then switch again.")}
    end
  end

  # An item with a heading of its own (an editor): no frame title above it.
  defp title_center?(_tab, true = _split?), do: false
  defp title_center?(%{type: module}, _split?), do: implements?(module, :title_center, 1)

  defp own_heading?(%{type: module}),
    do: implements?(module, :own_heading?, 0) and module.own_heading?()

  defp item_closing?(%{type: module, state: state}),
    do: implements?(module, :closing?, 1) and module.closing?(state)

  # A message for the items. An editor's names its tab
  # (`{:workbench_item, key, message}`, the editor's `host_tag`) and goes
  # to that tab alone: several editors can be drawn at once, two of a kind
  # too, one in each pane.
  # A message for a tab that is gone (closed, or re-keyed when a new test
  # was saved) is dropped.
  defp route_to_items(socket, {:workbench_item, key, message}) do
    case Tabs.get(socket.assigns.tabs, key) do
      nil ->
        Logger.debug(
          "[Workbench] Dropping #{inspect(message, limit: 20)} for #{inspect(key)}: no such tab"
        )

        {:ok, socket}

      tab ->
        offer(socket, tab, message)
    end
  end

  # An editing session's message goes to the tab whose editor is in that
  # session (`Item.editing_key/1`).
  defp route_to_items(socket, {:editing, session_key, _message} = message) do
    socket.assigns.tabs.tabs
    |> Enum.find(fn %{type: module} = tab ->
      implements?(module, :editing_key, 1) and module.editing_key(tab) == session_key
    end)
    |> case do
      nil ->
        Logger.debug("[Workbench] Dropping a message of session #{inspect(session_key)}: no tab")
        {:ok, socket}

      tab ->
        offer(socket, tab, message)
    end
  end

  # A pipeline saved, deleted or released, a tenant's triggers, registry schemas or
  # API definitions changed, its pipeline tests' updates settled, checked
  # or run: every tab hears of it, since several can draw the same
  # pipeline, or call it, or list it (`OtherPipelines`, an API definition's
  # schemas and releases, a flow's Tests tab), and none of them stops the
  # others.
  defp route_to_items(socket, message)
       when elem(message, 0) in [
              :pipeline_changed,
              :pipelines_deleted,
              :pipelines_released,
              :request_draft_changed,
              :request_draft_deleted,
              :triggers_changed,
              :pipeline_schemas_changed,
              :api_definitions_changed,
              :pipeline_test_updates_changed,
              :pipeline_test_staleness_complete,
              :pipeline_test_run,
              :pipeline_test_review_closed
            ] do
    socket =
      Enum.reduce(socket.assigns.tabs.tabs, socket, fn %{key: key}, socket ->
        # A tab an earlier one's effects closed is not offered it.
        case Tabs.get(socket.assigns.tabs, key) do
          nil ->
            socket

          tab ->
            case offer(socket, tab, message) do
              {:ok, socket} -> socket
              :unhandled -> socket
            end
        end
      end)

    {:ok, socket}
  end

  # Anything else: the drawn tabs first (the focused pane's, then the other
  # panes' in tree order), then the rest.
  defp route_to_items(socket, message) do
    tabs = socket.assigns.tabs
    drawn = Tabs.drawn(tabs)
    {first, rest} = Enum.split_with(tabs.tabs, &(&1.key in drawn))
    first = Enum.sort_by(first, &Enum.find_index(drawn, fn key -> key == &1.key end))

    Enum.reduce_while(first ++ rest, :unhandled, fn tab, :unhandled ->
      case offer(socket, tab, message) do
        {:ok, socket} -> {:halt, {:ok, socket}}
        :unhandled -> {:cont, :unhandled}
      end
    end)
  end

  defp offer(socket, tab, message) do
    %{tabs: tabs, current_user: user} = socket.assigns

    ctx = %{
      current_user: user,
      tenant_id: tab.tenant_id,
      shown?: tab.key in Tabs.drawn(tabs),
      pane: Tabs.pane_of(tabs, tab.key)
    }

    case Host.handle_info(message, tab, ctx) do
      {:ok, state, effects} -> {:ok, apply_effects(socket, tab.key, state, effects)}
      :unhandled -> :unhandled
    end
  end

  # The tab's new state, then what its item asked for, in order.
  defp apply_effects(socket, key, state, effects) do
    socket = assign(socket, :tabs, Tabs.put_state(socket.assigns.tabs, key, state))

    {socket, _key} =
      Enum.reduce(effects, {socket, key}, fn
        :close, {socket, key} ->
          {change(socket, &Tabs.close(&1, key)), key}

        {:rekey, new_key}, {socket, key} ->
          {change(socket, &Tabs.rekey(&1, key, new_key)), new_key}

        # The tab that has the key stays, and so does this one, under its old.
        {:rekey_if_free, new_key}, {socket, key} ->
          if Tabs.open?(socket.assigns.tabs, new_key),
            do: {socket, key},
            else: {change(socket, &Tabs.rekey(&1, key, new_key)), new_key}

        {:notify, level, message}, {socket, key} ->
          {Host.notify(socket, level, message), key}

        {:push_event, event, payload}, {socket, key} ->
          {push_event(socket, event, payload), key}

        :persist, {socket, key} ->
          {persist(socket), key}

        :called_drafts, {socket, key} ->
          {schedule_called_drafts(socket), key}
      end)

    socket
  end

  defp implements?(module, function, arity), do: Item.implements?(module, function, arity)

  # The user moved to a tab (selected it, or opened it) from another tab
  # or from the page (the Workbench empty or minimised): the hook adds a
  # browser history entry for the new tab, after marking the current one
  # with what was on screen (`workbench:history`, `from` nil for the page),
  # so Back shows it again.
  defp with_history(socket, fun) do
    from = on_screen(socket.assigns.tabs)
    socket = fun.(socket)
    to = on_screen(socket.assigns.tabs)

    if to && from != to,
      do: push_event(socket, "workbench:history", %{from: from, to: to}),
      else: socket
  end

  # The tab on screen, or nil when the page is.
  defp on_screen(%{minimised?: true}), do: nil

  defp on_screen(tabs) do
    case Tabs.selected(tabs) do
      %{key: key} -> key
      nil -> nil
    end
  end

  # Every change of the tabs comes through here, so it also tells the page's
  # assistant what is on screen (`Workbench.publish_on_screen/2`), and saves
  # a named Workbench after a pause (`schedule_save/1`). The browser's copy
  # names the Workbench shown and keeps Scratch's tabs while it is not.
  defp persist(socket) do
    %{tabs: tabs, current: current, scratch: scratch} = socket.assigns

    payload =
      tabs
      |> Tabs.to_storage()
      |> Map.put(:workbench, current && %{id: current.id, name: current.name})
      |> Map.put(:scratch, scratch)
      |> Map.put(:none, socket.assigns.none?)

    socket
    |> hold_new_drafts()
    |> publish_on_screen()
    |> push_event("workbench:persist", payload)
    |> schedule_save()
  end

  # A test or pipeline not saved yet has its draft in an editing session that
  # ends, and takes the draft along, a while after its last participant
  # left; and a tab not drawn has left. So this process holds the session of
  # each such tab (`Session.hold/1`), open or set aside, and lets go of those
  # whose tab is gone.
  defp hold_new_drafts(%{assigns: %{held_sessions: held}} = socket) do
    aside = Enum.flat_map(socket.assigns.aside, fn {_tenant_id, %{tabs: tabs}} -> tabs end)

    wanted =
      for %{type: module} = tab <- socket.assigns.tabs.tabs ++ aside,
          implements?(module, :new_draft_key, 1),
          key = module.new_draft_key(tab),
          pid = Sessions.lookup(key),
          into: %{},
          do: {pid, key}

    for pid <- held, not is_map_key(wanted, pid), do: Session.release(pid)

    holding =
      for {pid, key} <- wanted, pid in held or hold_session(pid, key), into: MapSet.new(), do: pid

    assign(socket, :held_sessions, holding)
  end

  defp hold_session(pid, key) do
    Session.hold(pid) == :ok
  catch
    :exit, reason ->
      Logger.warning("[Workbench] The draft #{inspect(key)} is not held: #{inspect(reason)}")
      false
  end

  # ---- Named Workbenches -----------------------------------------------------

  defp open_switcher(socket, anchor) do
    %{current_user: user, page_tenant_id: tenant_id} = socket.assigns
    saved = Saved.list(user, tenant_id)

    socket
    |> assign(:switcher, :menu)
    |> assign(:switcher_anchor, anchor)
    |> assign(:name_form, nil)
    |> assign(:saved_list, saved)
    |> assign(:held, for(%{id: id} <- saved, Saved.held_elsewhere?(id), do: id))
  end

  defp close_switcher(socket),
    do: assign(socket, switcher: nil, name_form: nil, switcher_item: nil)

  # Not when the switch did not happen: the page stays, and was told why.
  defp open_picked(socket, nil), do: socket
  defp open_picked(%{assigns: %{none?: true}} = socket, _item), do: socket
  defp open_picked(socket, {key, behind}), do: open_from_page(socket, key, behind)

  # An item's own page opens it as a tab. The page goes to `behind`, so that
  # the item is not open twice; it stays when the tab did not open.
  defp open_from_page(socket, key, "/" <> _path = behind) do
    tenant_id = socket.assigns.page_tenant_id
    socket = open_item(socket, key, tenant_id)

    if open_key(socket.assigns.tabs, key, tenant_id),
      do: push_event(socket, "workbench:behind", %{href: behind}),
      else: socket
  end

  defp open_from_page(socket, key, _none),
    do: open_requested(socket, key, socket.assigns.page_tenant_id)

  # The user's named Workbenches in the page's tenant, for the command
  # palette's Switch Workbench entries (`palette_entries/1`) as well as the
  # switcher: read once the hook has said what it kept (`init`), and again
  # when the tenant, a name or the list changes here. A Workbench named in
  # another browser tab shows from the next page load or switcher opening.
  defp refresh_saved_list(%{assigns: %{initialised?: true, active?: true}} = socket) do
    %{current_user: user, page_tenant_id: tenant_id} = socket.assigns
    assign(socket, :saved_list, Saved.list(user, tenant_id))
  end

  defp refresh_saved_list(socket), do: socket

  defp switcher_anchor(%{"left" => left, "top" => top})
       when is_number(left) and is_number(top) and left >= 0 and top >= 0,
       do: %{left: round(left), top: round(top)}

  defp switcher_anchor(%{"left" => left, "bottom" => bottom})
       when is_number(left) and is_number(bottom) and left >= 0 and bottom >= 0,
       do: %{left: round(left), bottom: round(bottom)}

  defp switcher_anchor(_params), do: nil

  # The name form's Save: names the Workbench shown (Scratch), starts a new
  # one with no tab, or renames the one shown.
  defp save_name(socket, :name, name) do
    %{current_user: user, page_tenant_id: tenant_id, tabs: tabs} = socket.assigns

    with {:ok, record} <- Saved.create(user, tenant_id, name, saved_snapshot_of(tabs)) do
      # A named one shown (not offered, but the event can say so) is saved
      # and let go: the tabs are the new one's from now on.
      {:ok, socket |> save_now() |> detach_current() |> hold_current(record) |> persist()}
    end
  end

  defp save_name(socket, :new, name) do
    %{current_user: user, page_tenant_id: tenant_id} = socket.assigns

    with {:ok, record} <- Saved.create(user, tenant_id, name, %{}) do
      {:ok, socket |> leave_current() |> hold_current(record) |> persist()}
    end
  end

  defp save_name(%{assigns: %{current: %{} = current}} = socket, :rename, name) do
    with {:ok, record} <- Saved.rename(socket.assigns.current_user, current.record, name) do
      current = %{current | name: record.name, record: record}
      {:ok, socket |> assign(:current, current) |> persist()}
    end
  end

  defp save_name(_socket, :rename, _name), do: {:error, "Scratch has no name to change"}

  # The browser's copy named a Workbench: this browser tab shows it again,
  # with the tabs the copy restored (newer than the saved ones), unless
  # another browser tab shows it now. A copy can be another tab's (a
  # duplicated browser tab copies sessionStorage), and only the user's own
  # choice moves a Workbench between tabs: here the tabs stay, in Scratch.
  # A Workbench gone, or of another tenant than the page's (whose tabs the
  # restore left out), leaves none: the tenant's latest free one is shown,
  # as on a new browser tab.
  defp show_stored(socket, id) do
    case Saved.get(socket.assigns.current_user, socket.assigns.page_tenant_id, id) do
      {:ok, record} ->
        if Saved.held_elsewhere?(record.id) do
          Logger.info(
            "[Workbench] Not showing saved Workbench #{id} again: another browser tab " <>
              "shows it; its tabs stay here, in Scratch"
          )

          socket
        else
          hold_current(socket, record)
        end

      {:error, reason} ->
        Logger.info(
          "[Workbench] Not showing saved Workbench #{id} again (#{inspect(reason)}); " <>
            "the tabs of the page's tenant stay, in Scratch"
        )

        if Tabs.empty?(socket.assigns.tabs), do: attach_latest(socket), else: socket
    end
  end

  # The tenant's latest named Workbench no other browser tab shows,
  # minimised, when this one shows nothing.
  defp attach_latest(socket) do
    %{current_user: user, page_tenant_id: tenant_id} = socket.assigns

    with %{id: id} <- Saved.latest_free(user, tenant_id),
         {:ok, record} <- Saved.get(user, tenant_id, id) do
      show_saved(socket, record, true)
    else
      nil ->
        socket

      {:error, reason} ->
        Logger.warning(
          "[Workbench] Could not show the latest saved Workbench: #{inspect(reason)}"
        )

        socket
    end
  end

  # The frame is on screen: a tab selected and not minimised, or an empty
  # Workbench opened.
  defp frame_shown?(%{tabs: tabs, empty_open?: empty_open?}) do
    (tabs.selected != nil and not tabs.minimised?) or (empty_open? and Tabs.empty?(tabs))
  end

  # For the header's Workbench button (`#workbench-state`).
  defp frame_state(assigns) do
    cond do
      frame_shown?(assigns) -> "open"
      Tabs.empty?(assigns.tabs) -> "empty"
      true -> "minimised"
    end
  end

  # The switcher's name for what is chosen.
  defp current_target(%{none?: true}), do: "none"
  defp current_target(%{current: nil}), do: "scratch"
  defp current_target(%{current: %{id: id}}), do: id

  defp switch_to(socket, target, minimised?) do
    case ask_before_leaving(socket) do
      {:ask, socket} -> socket
      :leave when target == "none" -> switch_to_none(socket)
      :leave when target == "scratch" -> switch_to_scratch(socket, minimised?)
      :leave -> switch_to_saved(socket, target, minimised?)
    end
  end

  # The user chose No Workbench or one: the hook keeps the last such choice
  # for a new browser tab.
  defp choose(%{assigns: %{none?: none?}} = socket, none?), do: socket

  defp choose(socket, none?),
    do: socket |> put_none(none?) |> push_event("workbench:choice", %{none: none?})

  # What waited for an item's page is of no use to a tab.
  defp put_none(socket, none?), do: assign(socket, none?: none?, handoff: nil)

  defp switch_to_none(socket) do
    kept? = not Tabs.empty?(socket.assigns.tabs)

    socket
    |> leave_current()
    |> choose(true)
    |> assign(:empty_open?, false)
    |> persist()
    |> notify_info(
      "No Workbench is selected. Items open as pages." <>
        if(kept?, do: " Your tabs are kept.", else: "")
    )
  end

  defp switch_to_scratch(socket, minimised?) do
    scratch = socket.assigns.scratch

    socket
    |> leave_current()
    |> choose(false)
    |> assign(:scratch, nil)
    |> restore_snapshot(scratch, minimised?)
    |> keep_empty_open(minimised?)
    |> persist()
  end

  defp switch_to_saved(socket, target, minimised?) do
    # Shown in another browser tab: it saves and lets go first, so the row
    # read here has its last change.
    if is_binary(target), do: Saved.take_over(target)

    case Saved.get(socket.assigns.current_user, socket.assigns.page_tenant_id, target) do
      {:ok, record} ->
        socket
        |> leave_current()
        |> show_saved(record, minimised?)
        |> keep_empty_open(minimised?)
        |> persist()

      {:error, reason} ->
        Logger.warning(
          "[Workbench] Could not switch to saved Workbench #{target}: #{inspect(reason)}"
        )

        notify_error(socket, "That Workbench is gone")
    end
  end

  # The active Workbench shown: restored from minimised, or its empty frame.
  defp open_frame(socket) do
    cond do
      frame_shown?(socket.assigns) -> socket
      Tabs.empty?(socket.assigns.tabs) -> assign(socket, :empty_open?, true)
      true -> change(socket, &Tabs.restore/1)
    end
  end

  defp minimise(socket) do
    socket |> assign(:empty_open?, false) |> change(&Tabs.minimise/1)
  end

  # After a switch: an empty Workbench chosen while the frame showed keeps
  # the frame up, empty.
  defp keep_empty_open(socket, minimised?) do
    assign(socket, :empty_open?, not minimised? and Tabs.empty?(socket.assigns.tabs))
  end

  defp show_saved(socket, record, minimised?) do
    socket |> hold_current(record) |> restore_snapshot(record.snapshot, minimised?)
  end

  defp hold_current(socket, record) do
    :ok = Saved.hold(record.id)
    _ = Saved.touch(socket.assigns.current_user, record)

    socket
    |> choose(false)
    |> assign(:current, %{id: record.id, name: record.name, record: record})
    |> assign(:saved_snapshot, record.snapshot)
  end

  # The tabs a snapshot keeps, read again into an empty Workbench; those
  # that no longer open (a pipeline deleted, an exchange gone with its
  # retention) are dropped and counted.
  defp restore_snapshot(socket, nil, _minimised?), do: socket

  defp restore_snapshot(socket, snapshot, minimised?) do
    socket = restore(socket, Map.put(snapshot, "minimised", minimised?))

    case Saved.tab_count(snapshot) - length(socket.assigns.tabs.tabs) do
      dropped when dropped > 0 ->
        notify_info(
          socket,
          "#{dropped} #{if(dropped == 1, do: "tab", else: "tabs")} no longer open " <>
            "and #{if(dropped == 1, do: "was", else: "were")} left out"
        )

      _none ->
        socket
    end
  end

  # The Workbench shown makes way for another: a named one is saved and let
  # go, Scratch's tabs are kept (`scratch`). Its tabs close; what would be
  # lost with them was asked about before (`ask_before_leaving/1`), and the
  # other editors keep their drafts (`Item.deactivate/1`).
  # No Workbench has no tab, and Scratch's are kept already.
  defp leave_current(%{assigns: %{none?: true}} = socket), do: socket

  defp leave_current(socket) do
    socket =
      case socket.assigns.current do
        nil ->
          tabs = socket.assigns.tabs
          scratch = if Tabs.empty?(tabs), do: nil, else: Saved.snapshot(Tabs.to_storage(tabs))
          assign(socket, :scratch, scratch)

        %{} ->
          socket |> save_now() |> detach_current()
      end

    change(socket, &Tabs.close_all/1)
  end

  # This browser tab stops showing its named Workbench; the tabs stay.
  defp detach_current(socket) do
    socket = socket |> cancel_save() |> assign(:save_failed?, false)

    case socket.assigns.current do
      %{id: id} ->
        :ok = Saved.release(id)
        socket |> assign(:current, nil) |> assign(:saved_snapshot, nil)

      nil ->
        socket
    end
  end

  # The named Workbench shown is gone from this browser tab (deleted, chosen
  # in another, a save that found no row): its tabs stay, as Scratch, and
  # Scratch's own tabs, kept aside while it showed, come back beside them.
  defp to_scratch(socket) do
    socket = detach_current(socket)

    case socket.assigns.scratch do
      nil ->
        persist(socket)

      scratch ->
        before = socket.assigns.tabs

        socket =
          socket
          |> assign(:scratch, nil)
          |> restore(Map.put(scratch, "minimised", before.minimised?))

        socket
        |> assign(:tabs, deactivate_left(socket.assigns.tabs, before))
        |> persist()
        |> schedule_called_drafts()
    end
  end

  defp put_stored_scratch(socket, %{"items" => [_ | _]} = scratch),
    do: assign(socket, :scratch, scratch)

  defp put_stored_scratch(socket, _scratch), do: socket

  # What a named Workbench keeps: what the browser keeps, but whether it was
  # minimised, which is this browser tab's.
  defp saved_snapshot_of(tabs),
    do: tabs |> Tabs.to_storage() |> Map.delete(:minimised) |> Saved.snapshot()

  defp schedule_save(%{assigns: %{current: %{}}} = socket) do
    socket = cancel_save(socket)
    assign(socket, :save_timer, Process.send_after(self(), :workbench_save, @save_ms))
  end

  defp schedule_save(socket), do: socket

  defp cancel_save(%{assigns: %{save_timer: nil}} = socket), do: socket

  defp cancel_save(socket) do
    Process.cancel_timer(socket.assigns.save_timer)
    assign(socket, :save_timer, nil)
  end

  # Saves the named Workbench's tabs, when they changed since the last save.
  # A save that fails (the Workbench deleted elsewhere) leaves the tabs open,
  # in Scratch.
  defp save_now(%{assigns: %{current: %{} = current}} = socket) do
    socket = cancel_save(socket)
    snapshot = saved_snapshot_of(socket.assigns.tabs)

    if snapshot == socket.assigns.saved_snapshot do
      socket
    else
      case Saved.save(socket.assigns.current_user, current.record, snapshot) do
        {:ok, record} ->
          socket
          |> assign(:saved_snapshot, snapshot)
          |> assign(:save_failed?, false)
          |> assign(:current, %{current | record: record})

        {:error, :gone} ->
          socket
          |> to_scratch()
          |> notify_error(
            "The Workbench #{current.name} is gone (deleted elsewhere). " <>
              "Its tabs stay open, in Scratch."
          )

        # It may pass: tried again later, said once (Saved logs each).
        {:error, _error} ->
          timer = Process.send_after(self(), :workbench_save, @save_retry_ms)

          socket
          |> assign(:save_timer, timer)
          |> then(fn socket ->
            if socket.assigns.save_failed?,
              do: socket,
              else: notify_error(socket, "Could not save the Workbench #{current.name}; retrying")
          end)
          |> assign(:save_failed?, true)
      end
    end
  end

  defp save_now(socket), do: socket

  # Only when what is on screen changed: a resize or an item's own
  # `:persist` keeps the same tabs drawn.
  defp publish_on_screen(socket) do
    on_screen =
      case Tabs.drawn(socket.assigns.tabs) do
        [] -> %{focused: nil, shown: []}
        [focused | shown] -> %{focused: focused, shown: shown}
      end

    if connected?(socket) and on_screen != socket.assigns.published_on_screen do
      Workbench.publish_on_screen(transport_pid(socket), on_screen)
      assign(socket, :published_on_screen, on_screen)
    else
      socket
    end
  end

  # What a link or the server asked for: a tab, or with No Workbench a page.
  defp open_requested(%{assigns: %{none?: true}} = socket, key, tenant_id),
    do: open_page(socket, key, tenant_id)

  defp open_requested(socket, key, tenant_id),
    do: with_history(socket, &open_item(&1, key, tenant_id))

  # The hook does the navigation (`Workbench.navigate/3`), so a page with
  # unsaved changes asks first.
  defp open_page(socket, key, tenant_id) do
    case Workbench.item_path(key, tenant_id) do
      nil ->
        Logger.warning("[Workbench] #{inspect(key)} has no page to open")
        notify_error(socket, "That has no page of its own. Select a Workbench to open it.")

      path ->
        socket |> assign(:handoff, {key, []}) |> Workbench.navigate(path, false)
    end
  end

  # A link's tab, opened or brought forward, pulses once on the client
  # (`workbench:opened`): the swap is too fast to see otherwise. A tab
  # restored on a reload does not.
  defp open_item(socket, key, tenant_id) do
    case open_key(socket.assigns.tabs, key, tenant_id) do
      nil ->
        load_and_open(socket, key, tenant_id)

      open ->
        socket
        |> reopen(open, key)
        |> change(&Tabs.open(&1, %{key: open}))
        |> push_event("workbench:opened", %{key: open})
    end
  end

  # The open tab `open` answers the request `key`; what the request carries
  # beside the key (`Item.reopen/2`) goes into its state.
  defp reopen(socket, open, key) do
    %{type: module} = tab = Tabs.get(socket.assigns.tabs, open)

    with true <- implements?(module, :reopen, 2),
         {:ok, {^module, id}} <- Workbench.parse_key(key) do
      assign(socket, :tabs, Tabs.put_state(socket.assigns.tabs, open, module.reopen(id, tab)))
    else
      _nothing_more -> socket
    end
  end

  # The open tab that shows `key` already: the tab of that key, or the one
  # its item names (`Item.open_key/2`, `/3` when the tenant matters).
  defp open_key(tabs, key, tenant_id) do
    if Tabs.open?(tabs, key) do
      key
    else
      case Workbench.parse_key(key) do
        {:ok, {module, id}} ->
          cond do
            implements?(module, :open_key, 3) -> module.open_key(id, tabs.tabs, tenant_id)
            implements?(module, :open_key, 2) -> module.open_key(id, tabs.tabs)
            true -> nil
          end

        :error ->
          nil
      end
    end
  end

  defp load_and_open(socket, key, tenant_id) do
    case load_tab(socket, key, tenant_id) do
      {:ok, tab} ->
        socket
        |> change(&(&1 |> beside_search(tab) |> Tabs.open(tab)))
        |> push_event("workbench:opened", %{key: tab.key})

      {:error, {:turned_off, name}} ->
        Logger.info("[Workbench] Not opening #{inspect(key)}: #{name} is turned off")
        notify_info(socket, "#{name} is turned off for this tenant")

      {:error, reason} ->
        Logger.warning("[Workbench] Could not open #{inspect(key)}: #{reason}")
        socket
    end
  end

  # In a split, what is opened from a search goes to the next pane, so the
  # results stay in sight. Another search opens where the user is.
  defp beside_search(%{minimised?: false, panes: [_, _ | _]} = tabs, %{type: type})
       when type != SearchItem do
    case Tabs.selected(tabs) do
      %{type: SearchItem} -> Tabs.focus(tabs, rem(tabs.focused + 1, length(tabs.panes)))
      _other -> tabs
    end
  end

  defp beside_search(tabs, _tab), do: tabs

  defp load_tab(socket, key, tenant_id) do
    Host.load(key, %{
      current_user: socket.assigns.current_user,
      tenant_id: tenant_id,
      page_url: socket.assigns[:page_url]
    })
  end

  # sessionStorage is the browser's to edit; a value that is not a list
  # restores no tabs rather than crashing the mount.
  defp stored_items(%{"items" => items}) when is_list(items), do: items
  defp stored_items(%{"items" => nil}), do: []

  defp stored_items(%{"items" => items}) do
    Logger.warning("[Workbench] Ignoring stored items that are not a list: #{inspect(items)}")
    []
  end

  defp stored_items(_stored), do: []

  # The tabs kept across a reload, read again in their order.
  defp restore(socket, stored) do
    tenant_id = socket.assigns.page_tenant_id

    tabs =
      stored
      |> stored_items()
      |> Enum.flat_map(fn
        %{"key" => key, "tenant_id" => ^tenant_id} = item ->
          case load_tab(socket, key, tenant_id) do
            {:ok, tab} ->
              [{tab, stored_pane(item["pane"])}]

            {:error, {:turned_off, name}} ->
              Logger.info("[Workbench] Not restoring #{inspect(key)}: #{name} is turned off")
              []

            {:error, reason} ->
              Logger.warning("[Workbench] Not restoring #{inspect(key)}: #{reason}")
              []
          end

        item ->
          Logger.info(
            "[Workbench] Not restoring #{inspect(item)}: not of the page's tenant " <>
              inspect(tenant_id)
          )

          []
      end)
      |> Enum.uniq_by(fn {tab, _pane} -> tab.key end)

    state =
      Tabs.restored(tabs, %{
        selected: stored["selected"],
        minimised?: stored["minimised"] == true,
        pinned?: stored["pinned"] == true,
        layout: stored["layout"],
        split: stored["split"],
        ratio: stored["ratio"],
        focused: stored["focused"],
        pane_selected: stored["pane_selected"]
      })

    # The tabs opened before the restore, after the stored ones, the last
    # of them selected (it is what the user just asked for).
    current = socket.assigns.tabs

    state =
      current.tabs
      |> Enum.reject(&Tabs.open?(state, &1.key))
      |> Enum.reduce(state, &Tabs.open(&2, &1))
      |> then(&if(current.selected, do: Tabs.select(&1, current.selected), else: &1))

    # Tabs back: an empty frame left open is not wanted once they go again.
    socket
    |> assign(:tabs, state)
    |> assign(:empty_open?, socket.assigns.empty_open? and Tabs.empty?(state))
  end

  # A stored tab's pane: an index the layout may have, else the first.
  defp stored_pane(pane) when is_integer(pane) and pane >= 0, do: pane
  defp stored_pane(_pane), do: 0

  # A turn of the user's assistant changed something in `tenant_id`
  # (`ConversationServer.user_topic/1`): each of that tenant's tabs that
  # holds no unsaved changes (it would close without asking,
  # `Item.request_close/1`) is read again, as on a reload, so it shows the
  # change. A flow tab is left as it is: it follows the pipeline's saves
  # itself (`follow_pipelines/2`) and holds an editing session. A tab that
  # no longer loads (its record deleted) keeps what it showed.
  defp refresh_tabs(socket, tenant_id) do
    tabs =
      Enum.reduce(socket.assigns.tabs.tabs, socket.assigns.tabs, fn tab, tabs ->
        with true <- tab.tenant_id == tenant_id and tab.type != PipelineFlowItem,
             :close <- ask_close(tab),
             {:ok, fresh} <- load_tab(socket, tab.key, tab.tenant_id),
             true <- fresh.key == tab.key do
          Tabs.put_state(tabs, tab.key, carry_over(tab, fresh.state))
        else
          {:error, reason} ->
            Logger.info(
              "[Workbench] Kept #{tab.key} as it was after an assistant write: #{inspect(reason)}"
            )

            tabs

          _kept ->
            tabs
        end
      end)

    assign(socket, :tabs, tabs)
  end

  defp carry_over(%{type: module, state: state}, fresh),
    do: if(implements?(module, :carry_over, 2), do: module.carry_over(state, fresh), else: fresh)

  # The page's URL, and from it the page's tenant: its `tenant_id`
  # parameter as `LiveUserAuth` resolves it, else the user's own. Read again
  # only when the parameter changes.
  defp put_page(socket, url) when is_binary(url) do
    uri = URI.parse(url)
    param = uri.query |> Kernel.||("") |> URI.decode_query() |> Map.get("tenant_id")
    path = uri.path || "/"
    socket = assign(socket, :page_url, path <> if(uri.query, do: "?" <> uri.query, else: ""))

    if param == socket.assigns.page_tenant_param do
      socket
    else
      tenant_id = resolve_tenant(socket.assigns.default_user, param)

      socket
      |> assign(:page_tenant_param, param)
      |> switch_tenant(tenant_id)
    end
  end

  defp put_page(socket, url) do
    Logger.warning("[Workbench] Ignoring a page URL that is not one: #{inspect(url)}")
    socket
  end

  # A named Workbench shown is saved and let go first, and Scratch's tabs
  # kept beside it are dropped: both are of the tenant left. Then the new
  # tenant's latest named Workbench no other browser tab shows comes back,
  # minimised (`attach_latest/1`), unless `attach: false` (a tab about to
  # open in it) or the hook has not said what it kept yet (`init`). Tabs with
  # changes only they hold are set aside for the tenant left, and those set
  # aside for the new one come back (`set_aside/2`, `bring_back/2`).
  defp switch_tenant(socket, tenant_id, opts \\ []) do
    if tenant_id == socket.assigns.page_tenant_id do
      socket
    else
      workbench_id = socket.assigns.current && socket.assigns.current.id

      socket =
        socket
        |> save_now()
        |> detach_current()
        |> assign(:scratch, nil)
        |> set_aside(workbench_id)

      socket =
        if Tabs.empty?(socket.assigns.tabs) do
          socket
        else
          Logger.info(
            "[Workbench] The page switched from tenant #{inspect(socket.assigns.page_tenant_id)} " <>
              "to #{inspect(tenant_id)}; clearing the Workbench"
          )

          change(socket, &Tabs.close_all/1)
        end

      if connected?(socket) and socket.assigns.active?,
        do: follow_pipelines(socket.assigns.page_tenant_id, tenant_id)

      socket = socket |> put_page_tenant(tenant_id) |> refresh_saved_list()

      show_tenants(socket, tenant_id, Keyword.get(opts, :attach, true))
    end
  end

  # What the page's new tenant has to show: the tabs set aside for it, else
  # its latest free named Workbench.
  defp show_tenants(%{assigns: %{aside: aside}} = socket, tenant_id, _attach?)
       when is_map_key(aside, tenant_id),
       do: bring_back(socket, tenant_id)

  defp show_tenants(
         %{assigns: %{initialised?: true, active?: true, none?: false}} = socket,
         _tenant_id,
         true
       ),
       do: socket |> attach_latest() |> persist()

  defp show_tenants(socket, _tenant_id, _attach?), do: socket

  # Keeps the tabs whose changes would be lost (`loses_changes/1`) for the
  # page's return to its tenant, as they are once no longer drawn, with the
  # named Workbench they were in. In this process only, as an open tab's.
  defp set_aside(socket, workbench_id) do
    socket = hold_new_drafts(socket)
    before = socket.assigns.tabs
    tabs = before |> Tabs.minimise() |> deactivate_left(before)

    case loses_changes(tabs.tabs) do
      [] ->
        assign(socket, :tabs, tabs)

      losing ->
        kept = %{workbench: workbench_id, tabs: Enum.map(losing, &elem(&1, 0))}

        socket
        |> assign(:tabs, tabs)
        |> update(:aside, &Map.put(&1, socket.assigns.page_tenant_id, kept))
        |> notify_info(
          "Workbench tabs with unsaved changes wait in the tenant you left, " <>
            "until you return to it: " <> Enum.map_join(kept.tabs, ", ", & &1.title)
        )
    end
  end

  # The named Workbench tabs set aside were in, shown again when it can be.
  defp show_left(socket, nil), do: socket

  defp show_left(socket, id) do
    with {:ok, record} <-
           Saved.get(socket.assigns.current_user, socket.assigns.page_tenant_id, id),
         false <- Saved.held_elsewhere?(record.id) do
      show_saved(socket, record, true)
    else
      reason ->
        Logger.info(
          "[Workbench] The tabs set aside come back in Scratch, not in saved Workbench #{id}: " <>
            if(reason == true, do: "another browser tab shows it", else: inspect(reason))
        )

        socket
    end
  end

  # The tabs set aside for `tenant_id`, minimised, in the named Workbench they
  # were in unless it is gone or another browser tab shows it; then, and for
  # Scratch's, in Scratch.
  defp bring_back(socket, tenant_id) do
    {%{workbench: id, tabs: kept}, aside} = Map.pop(socket.assigns.aside, tenant_id)

    # Tabs come back, so No Workbench, if it was chosen meanwhile, ends here;
    # it stays the user's last choice, for a new browser tab.
    socket
    |> assign(:aside, aside)
    |> put_none(false)
    |> show_left(id)
    |> change(fn tabs ->
      kept
      |> Enum.reduce(tabs, fn tab, tabs ->
        if Tabs.open?(tabs, tab.key),
          do: Tabs.put_state(tabs, tab.key, tab.state),
          else: Tabs.open(tabs, tab)
      end)
      |> Tabs.minimise()
    end)
  end

  # The page tenant's pipeline saves (`Changes.Meta`), whoever made them:
  # a flow tab draws a save made outside its draft, an agent's or another
  # user's, which no editing session tells it of (`route_to_items/2`). Its
  # trigger changes likewise, for a flow tab's Triggers sheet, its
  # registry schema writes, for an API definition tab's Schemas, its API
  # definition writes and releases, for that tab's Releases, and its
  # pipeline tests' verdicts, checks and runs, for a flow tab's Tests counts.
  defp follow_pipelines(old, new) do
    if old, do: Host.unfollow_tenant(old)
    if new, do: Host.follow_tenant(new)
    :ok
  end

  # The page's tenant, and the user acting in it, as `LiveUserAuth` gives the
  # page its own: policies compare the actor's `current_tenant_id`, so with
  # the stored default a save in the tenant of a `?tenant_id=` was refused.
  # `default_user` keeps the stored one, for a page that names no tenant.
  defp put_page_tenant(socket, tenant_id) do
    user = socket.assigns.default_user

    user =
      if user.current_tenant_id == tenant_id,
        do: user,
        else: %{user | current_tenant_id: tenant_id, current_tenant: nil}

    socket
    |> assign(:page_tenant_id, tenant_id)
    |> assign(:current_user, user)
  end

  defp resolve_tenant(user, param) when param in [nil, ""], do: default_tenant(user)

  defp resolve_tenant(user, param) do
    case LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => param}, user) do
      {:ok, tenant} ->
        tenant.id

      {:error, reason} ->
        # The page itself refuses it the same way and falls back to the
        # user's own tenant (LiveUserAuth logs that too).
        Logger.warning(
          "[Workbench] The page's tenant_id #{inspect(param)} is refused (#{reason}); " <>
            "using the user's own"
        )

        default_tenant(user)
    end
  end

  # The user's stored default tenant, only while they may still work in it.
  # The Workbench is rendered from the root layout, outside the page's
  # `live_session`, so `LiveUserAuth`'s tenant resolution never runs on it
  # and its `current_user` carries the persisted `current_tenant_id`, which
  # nothing clears when a membership is removed or disabled or the tenant
  # is disabled. Taken as is, a removed member's Workbench followed that
  # tenant's PubSub topics and loaded its items; it is put through the same
  # check as a `?tenant_id=` instead, and a refusal leaves no tenant.
  defp default_tenant(%{current_tenant_id: nil}), do: nil

  defp default_tenant(user) do
    case LiveUserAuth.resolve_tenant_from_params(
           %{"tenant_id" => user.current_tenant_id},
           user
         ) do
      {:ok, tenant} ->
        tenant.id

      {:error, reason} ->
        Logger.warning(
          "[Workbench] User #{user.id}'s default tenant #{user.current_tenant_id} is refused " <>
            "(#{reason}); the Workbench has no tenant"
        )

        nil
    end
  end
end
