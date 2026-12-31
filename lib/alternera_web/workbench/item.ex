defmodule AlterneraWeb.Workbench.Item do
  @moduledoc """
  An item type of the Workbench (`AlterneraWeb.WorkbenchLive`): what a
  tab can show. The module is also the LiveComponent that draws the
  selected tab, with the tab's `state` and the context it was opened in.

  A key is `"<type>:<id>"` (`"trace:<exchange id>"`). `load/2` runs when a
  tab opens and when a reload restores it, as the signed-in user in the
  tab's tenant; whatever it returns is the tab's state until the tab
  closes. Only the selected tab's component is rendered, so switching
  draws a tab again from that state without reading it again.

  The component is also given the pane it is drawn in (`pane`). Every pane
  draws its selected tab, two of a kind too (two pipeline editors side by
  side), so the component puts its pane's prefix (`Workbench.dom_prefix/1`)
  before every DOM id it draws and hands it to
  the editor or viewer it draws (their `dom_prefix`).

  The component keeps its tab's state current by sending
  `{:workbench_item_state, key, state}` to its own process (the
  Workbench's), moves the page behind with `AlterneraWeb.Workbench.navigate/3`,
  opens another tab with `{:workbench_open, key, tenant_id}` and closes its
  own, without asking, with `{:workbench_close, key}`.

  ## An item that hosts an editor

  The optional callbacks are for an item whose component is a live
  component that talks to its LiveView process (the test editor,
  `Workbench.TestEditorItem`):

    * `handle_info/3`: a message the Workbench does not know goes to the
      tab it names. The editor names its tab: drawn in the Workbench it
      sends `{:workbench_item, tab_key, message}` (its `host_tag`), and the
      message goes to that tab alone. A message of an editing session,
      `{:editing, session_key, message}`, goes to the tab whose editor is in
      that session (`editing_key/1`). Any other message is offered to the
      drawn tabs first (the focused pane's, then the others' in tree order), then to
      the rest in their order; the first that does not answer `:unhandled`
      takes it. It answers the tab's new state and effects for the
      Workbench to apply (`t:effect/0`).
    * `editing_key/1`: the editing session the tab's editor joins, so a
      session's messages reach that tab even when two editors are drawn.
    * `request_close/1`: Close, × and Escape all ask
      first; `{:ask, state}` keeps the tab open, selected, showing the
      question in `state`.
    * `keeps_draft?/1`: whether the unsaved changes `request_close/1` asks
      about outlast the tab, in a draft on the server that opening it again
      finds. Without the callback they do not: they are the tab's alone, so
      a switch of Workbench asks first too, as does leaving the item's own
      page, and a switch of tenant sets the tab aside.
    * `new_draft_key/1`: the editing session that holds the draft of a
      document not saved yet, or nil. It goes when nobody is in it, so the
      Workbench holds it while the tab is there, drawn or not.
    * `carry_over/2`: the tab was read again under a drawn editor (an
      assistant's write); the item carries over what that editor told the
      old state and will not say again, such as the session it is in.
    * `closing?/1`: the frame leaves out its own Close while the item asks.
    * `deactivate/1`: the tab is no longer drawn (another tab was
      selected, it closed, the Workbench minimised or cleared); the item
      lets go of what its component held (an editing session).
      `deactivate/2` is the same with the tabs open after the change, for
      an item that shares something between its tabs (a resource UI tab's
      PubSub topics); the Workbench takes it when an item has it.
    * `key/1` and `open_key/2` (or `open_key/3`): a tab whose key is known only once it has
      loaded (a new test, `"test:new?type=mock"`, opens as
      `"test:new:<uuid>"`), and which open tab already answers a request.
    * `reopen/2`: a request that an open tab answers (`open_key/2`) may
      carry more than the key (the pipeline editor's preview exchange,
      `"pipeline-flow:<id>?exchange=<id>"`); the tab's state follows it before
      the tab is selected.
    * `storage_key/1`: what a reload asks for again, when the tab's key
      does not say all of it (the pipeline editor's preview exchange).
  """

  @typedoc """
  What `handle_info/3` asks the Workbench to do with the tab: close it
  (without asking), give it another key (in place, keeping its position and
  selection), toast, push an event to the page, keep what a reload
  restores (`storage_key/1` changed), or settle after a pause which
  called pipelines' drafts the pipeline tabs preview on (`:called_drafts`,
  a pipeline editor's draft changed, `PipelineFlowItem`).
  """
  @type effect ::
          :close
          | {:rekey, String.t()}
          | {:rekey_if_free, String.t()}
          | {:notify, :success | :error | :info | :warning, String.t()}
          | {:push_event, String.t(), map()}
          | :persist
          | :called_drafts

  @typedoc """
  What `handle_info/3` is told beside the tab: the user, the tab's tenant,
  whether it is drawn (in either pane), and the pane it is in (nil for none),
  whose `Workbench.dom_prefix/1` its components' ids carry.
  """
  @type info_ctx :: %{
          current_user: term(),
          tenant_id: String.t() | nil,
          shown?: boolean(),
          pane: AlterneraWeb.Workbench.place() | nil
        }

  @optional_callbacks key: 1,
                      open_key: 2,
                      open_key: 3,
                      reopen: 2,
                      storage_key: 1,
                      handle_info: 3,
                      request_close: 1,
                      keeps_draft?: 1,
                      new_draft_key: 1,
                      carry_over: 2,
                      closing?: 1,
                      deactivate: 1,
                      deactivate: 2,
                      pins_frame?: 0,
                      own_heading?: 0,
                      heading: 1,
                      title_center: 1,
                      title_center?: 1,
                      editing_key: 1

  @typedoc """
  What the item reads under: the signed-in user, the tab's tenant and the page's
  address under the Workbench (`page_url`, path and query; nil before the
  page said), whose carried parameters an item may open with (a flow
  tab's `pipeline_layout` and `pipeline_tab`).
  """
  @type ctx :: %{
          required(:current_user) => term(),
          required(:tenant_id) => String.t() | nil,
          optional(:page_url) => String.t() | nil
        }

  @doc "The type in the key, `\"trace\"`."
  @callback type() :: String.t()

  @doc "Whether `id` (the key after the type) names something of this type."
  @callback valid_id?(id :: String.t()) :: boolean()

  @doc """
  The address that shows `id` (one `valid_id?/1` took) without the
  Workbench: a path and its query, whose nil values are left out, or nil
  while the item has no page. An item with its tenant in the id gives it as
  `tenant_id`. Asked through `AlterneraWeb.Workbench.item_path/2`.
  """
  @callback path(id :: String.t()) ::
              {path :: String.t(), query :: [{atom() | String.t(), String.t() | nil}]} | nil

  @doc "Reads what the tab shows; `{:error, reason}` opens nothing (the caller logs it)."
  @callback load(id :: String.t(), ctx()) :: {:ok, state :: term()} | {:error, term()}

  @doc "The tab's label."
  @callback title(state :: term()) :: String.t()

  @doc """
  The frame's heading and the tab's tooltip, when the label is a shortened
  form of it (an exchange's method and path, `"GET /v1/parts/1"`, for
  its method and URL). Without it both are `title/1`.
  """
  @callback heading(state :: term()) :: String.t()

  @doc """
  The buttons for the selected tab in the corner of the Workbench's frame
  (or in its pane's footer), given `state`, `target` (a selector of the
  item component's element) and `pane`, the pane it is in: a footer's ids
  go through `Workbench.pane_id/2`, so two tabs of a kind, one in each
  pane, do not share them.
  """
  @callback actions(assigns :: map()) :: Phoenix.LiveView.Rendered.t()

  @doc """
  The tab's key for the `state` `load/2` read, when it is not the key the
  tab was asked for.
  """
  @callback key(state :: term()) :: String.t()

  @doc "The key of an open tab (`tabs`) that already shows what `id` asks for, or nil."
  @callback open_key(id :: String.t(), tabs :: [map()]) :: String.t() | nil

  @doc """
  `open_key/2` for an item whose answer depends on the tenant asked in
  (`tenant_id`): a tab of another tenant does not answer it. The Workbench
  takes this one when an item has it.
  """
  @callback open_key(id :: String.t(), tabs :: [map()], tenant_id :: String.t() | nil) ::
              String.t() | nil

  @doc "The open tab `tab`'s state for a request `id` it answers (`open_key/2`)."
  @callback reopen(id :: String.t(), tab :: map()) :: state :: term()

  @doc "The key a reload opens the tab with, when not its own key."
  @callback storage_key(state :: term()) :: String.t()

  @doc """
  Whether a tab of this type pins the Workbench's frame from its first
  opening (an editor, which is where the work grows), rather than from the
  second tab as a viewer does (`Tabs`).
  """
  @callback pins_frame?() :: boolean()

  @doc """
  Whether the item draws a heading of its own (an editor's sticky heading):
  the frame then shows no title of its own and floats its controls over the
  item's top-right corner (`alternera_modal`'s `float_header`), instead of a
  heading row that repeats the tab's label above the item's.
  """
  @callback own_heading?() :: boolean()

  @doc """
  What the frame's title row shows in its centre, called as `actions/1` is,
  while `title_center?/1` says there is something to show. Unsplit only;
  split in panes the frame has no title, and the component is not told
  `in_frame?: true`, so it draws this itself.
  """
  @callback title_center(assigns :: map()) :: Phoenix.LiveView.Rendered.t()

  @doc "Whether `title_center/1` has anything to show."
  @callback title_center?(state :: term()) :: boolean()

  @doc "The key of the editing session the tab's editor joins (`Editing.Sessions.key/3`)."
  @callback editing_key(tab :: map()) :: term()

  @doc "A message for the tab (`tab`), or `:unhandled`."
  @callback handle_info(message :: term(), tab :: map(), info_ctx()) ::
              {:ok, state :: term(), [effect()]} | :unhandled

  @doc "Whether the tab may close now, or asks first (`{:ask, state}`)."
  @callback request_close(tab :: map()) :: :close | {:ask, state :: term()}

  @doc "Whether the tab's unsaved changes stay in a server draft once it is closed without an answer."
  @callback keeps_draft?(tab :: map()) :: boolean()

  @doc "The editing session of the draft of a document not saved yet, or nil."
  @callback new_draft_key(tab :: map()) :: term() | nil

  @doc "The state read again (`fresh`) for a tab, with what its drawn editor told `state`."
  @callback carry_over(state :: term(), fresh :: term()) :: term()

  @doc "Whether the item shows its own question in place of the frame's Close."
  @callback closing?(state :: term()) :: boolean()

  @doc "The tab's state once it is no longer drawn."
  @callback deactivate(tab :: map()) :: state :: term()

  @doc "`deactivate/1` with the tabs open after the change (the tab's own among them while it stays open)."
  @callback deactivate(tab :: map(), tabs :: [map()]) :: state :: term()

  @doc "Whether item type `module` implements the optional callback `function`/`arity`."
  @spec implements?(module(), atom(), non_neg_integer()) :: boolean()
  def implements?(module, function, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, function, arity)
end
