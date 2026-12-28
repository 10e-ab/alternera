defmodule AlterneraWeb.PipelinesLive.FlowExecutions do
  @moduledoc """
  The flow's **Executions** mode (`FlowState`'s `details_tab: :executions`,
  its `executions`): the pipeline's newest recorded executions in a column
  left of the diagram (`FlowExecutionsPanel`), and the diagram showing the
  one picked as it was recorded, or previewed against a revision
  (`FlowExecutionMode`).

    * `enter/2` reads the list, every time the tab is shown. One execution
      is always picked while there is one to pick (`ensure_pick/2`): the one
      held, else the exchange the preview shows (the one a link came from),
      else the newest row. An exchange the list does not hold is pinned over
      it (`pinned/1`), so a link to an older one needs no other time range.
    * The time range and the page (`executions_window`) are the app's: the
      `range_select` control and its `time_range`, `time_at`, `date_from`
      and `date_to`, Today by default, and the pipelines Executions tab's
      `pipelines_exec_page`, 20 rows a page. `change_range/3`, `step_range/3`,
      `change_dates/3`, `change_page/3` and `refresh/2` read the list again
      and keep a pick still offered; a changed window goes back to page 1,
      and a rolling range ends at the moment of the read. The flow page keeps
      them in its address (`url_params/1`, `put_params/3`); a Workbench tab
      opens on the page's under it and writes its own back there
      (`shared_params/1`, `FlowCanvas`).
    * `pick/3` makes a row's exchange the flow's opened exchange
      (`FlowState.open_exchange/2`), so it stays the Preview exchange in
      Configuration. It shows the Execution tab of the details column.
    * With something selected on the diagram the details column holds two
      tabs (`panel`), as History's does: the execution's panel and the
      selection's details. A selection shows its tab (`show_selection/1`),
      `show_panel/2` switches, and no selection means no tabs.
    * `connect/3` saves the bond between the pipeline and the exchange:
      `source_exchange_id`, with a copy of the exchange and its executions
      that outlives the traffic rows (`Pipeline`'s `:connect_exchange`). No
      revision and no save, unless a draft is open: its Save writes the
      pipeline and would otherwise find it moved, so the link goes in the
      draft.
    * `replay/3` asks the host to open the Replay dialog on an exchange the
      flow offers (`take_replay/1`, `PipelinesLive.ReplayHost`), or with none
      named, on Executions, the picked execution's; on another tab or with
      none picked it opens the chooser
      of the pipelines list (`PipelinesLive.ReplayPicker`: the connected
      exchange, the newest requests, the API examples, a new request), and
      `replay_pick/3` asks for what is picked there. The
      connected exchange, once gone, goes from the pipeline's copy. Not for
      a private pipeline, which no request reaches, nor another exchange no
      longer stored.

  The window functions take any map holding `executions_window`, and read
  a list only when it also holds `executions`: the test editor's Executions
  tab (`TestsLive.Editor.Tabs`) keeps its window the same way.

  An exchange the pipeline is connected to that the list does not hold
  (older than the list, or gone) is pinned over it (`pinned/1`), and
  previews from the pipeline's copy once it is gone.

  ## The query

  `pipeline_executions` is partitioned by tenant and by week on its UUIDv7
  `id` (`LastMatch`'s "The query"), and the window becomes an id floor and
  ceiling (`DatetimeHelpers.id_bounds/1`). `pipeline_id` has no index, so a
  wide range walks the primary key: as the pipelines Executions tab does for
  a filtered list, the walk is held to the tenant's newest
  `monitor_max_scan_rows` rows (`ScanCap`, the sidebar says when) and the
  read to #{5} seconds, offset paging over `summary`-free rows. Past the end
  of the list only an empty page pays for a count, to show the last page.
  """

  require Ash.Query
  require Logger

  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias AlterneraWeb.Periods
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.PreviewSetup
  alias AlterneraWeb.PipelinesLive.ReplayPicker
  alias AlterneraWeb.PipelinesLive.ReplayRequest
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias AlterneraWeb.TestWriteAccess

  @per_page 20
  @default_range :today
  # What `DatetimeHelpers.window/7` reads a custom range that does not parse
  # as, in minutes: a day, never an unbounded scan.
  @unread_custom_minutes 1_440
  @read_ms 5_000
  # The app's parameter (`ExecutionsTab`'s `@page_param`).
  @page_param "pipelines_exec_page"
  # A page from the URL past this is past any list: it reads as past the end
  # rather than as an offset Postgres refuses.
  @max_page 1_000_000

  @type row :: %{
          id: String.t() | nil,
          exchange_id: String.t() | nil,
          at: DateTime.t() | nil,
          method: String.t() | nil,
          path: String.t() | nil,
          revision: pos_integer() | nil,
          draft_run?: boolean(),
          time_us: non_neg_integer() | nil,
          success?: boolean() | nil,
          error: String.t() | nil,
          status: pos_integer() | :gone | nil,
          replay_of: String.t() | nil,
          async_run: %{step_id: String.t() | nil, started_by: String.t() | nil} | nil,
          consumed: %{message_id: term(), receive_count: term()} | nil
        }

  @type t :: %{
          rows: [row()],
          has_next?: boolean(),
          scan_capped_from: DateTime.t() | nil,
          scan_cap_limit: pos_integer() | nil,
          picked: String.t() | nil,
          arrived: String.t() | nil,
          panel: :selection | :execution
        }

  @typedoc "The list's time range and page, read from and kept in the address."
  @type window :: %{
          range: pos_integer() | :today | :week | :month | :custom,
          anchor: Date.t() | DateTime.t() | nil,
          date_from: String.t(),
          date_to: String.t(),
          errors: map(),
          page: pos_integer()
        }

  @doc "Today, page 1."
  @spec default_window() :: window()
  def default_window do
    %{range: @default_range, anchor: nil, date_from: "", date_to: "", errors: %{}, page: 1}
  end

  @doc "The range that does not count as changed, as the control's `default`."
  @spec default_range() :: String.t()
  def default_range, do: to_string(@default_range)

  @doc "A page's rows."
  @spec per_page() :: pos_integer()
  def per_page, do: @per_page

  @doc "The time zone windows are read in: the viewer's, as `LastMatch`'s."
  @spec timezone(term()) :: String.t()
  def timezone(user), do: (user && Map.get(user, :timezone)) || "UTC"

  @doc """
  The app's time range as the address names it, for the page under a Workbench
  tab: what `url_params/1` holds but this list's own page.
  """
  @spec shared_params(FlowState.t()) :: %{String.t() => String.t()}
  def shared_params(state),
    do:
      state
      |> url_params()
      |> Map.delete(@page_param)
      |> Map.merge(FlowExecutionMode.url_params(state))

  @doc """
  The window URL params name, as `user` reads them. Anything that does not
  read falls back to the default; a custom range with dates that do not
  read keeps them, with their errors, and lists the last day.
  """
  @spec window_from_params(map(), term()) :: window()
  def window_from_params(params, user) do
    range = DatetimeHelpers.parse_time_range(text(params["time_range"]), @default_range)
    custom? = range == :custom
    date_from = if custom?, do: text(params["date_from"]) || "", else: ""
    date_to = if custom?, do: text(params["date_to"]) || "", else: ""

    %{
      range: range,
      anchor: Periods.parse_anchor(range, text(params["time_at"]), timezone(user)),
      date_from: date_from,
      date_to: date_to,
      errors:
        if(custom?,
          do: FilterHelpers.validate_date_range_fields(%{}, date_from, date_to),
          else: %{}
        ),
      page: parse_page(params[@page_param])
    }
  end

  defp text(value) when is_binary(value), do: value
  defp text(_list_or_map), do: nil

  @doc "A page as an address or a pager names it: anything but a positive integer is 1."
  @spec parse_page(term()) :: pos_integer()
  def parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 0 -> min(page, @max_page)
      _other -> 1
    end
  end

  def parse_page(_none), do: 1

  @doc """
  The address's parameters for the state's window; `""` for one the
  address should drop, as a default is.
  """
  @spec url_params(FlowState.t() | window()) :: %{String.t() => String.t()}
  def url_params(%{executions_window: window}), do: url_params(window)

  def url_params(%{range: range} = window) do
    %{
      "time_range" => if(range == @default_range, do: "", else: to_string(range)),
      "time_at" => Periods.to_param(window.anchor) || "",
      "date_from" => window.date_from,
      "date_to" => window.date_to,
      @page_param => if(window.page > 1, do: to_string(window.page), else: "")
    }
  end

  @doc """
  The window the address names, on the flow page: nothing happens while it
  is the one the state holds (a patch of the flow's own); otherwise the list
  is read again when it shows.
  """
  @spec put_params(FlowState.t(), map(), term()) :: FlowState.t()
  def put_params(state, params, user) do
    window = window_from_params(params, user)

    if url_params(window) == url_params(state) do
      state
    else
      reload(%{state | executions_window: window}, user)
    end
  end

  @doc """
  A range picked (the select's value). `""` is the option naming an earlier
  window: the range and its anchor stay. `custom` shows the dates and reads
  nothing until they are in.
  """
  @spec change_range(map(), String.t(), term()) :: map()
  def change_range(state, "", _user), do: state

  def change_range(state, "custom", _user) do
    window = %{state.executions_window | range: :custom, anchor: nil}
    %{state | executions_window: window}
  end

  def change_range(state, value, user) do
    window = %{
      default_window()
      | range: DatetimeHelpers.parse_time_range(value, @default_range)
    }

    reload(%{state | executions_window: window}, user)
  end

  @doc "The range's ‹ ›: the window before or after (`Periods.step_target/6`)."
  @spec step_range(map(), String.t(), term()) :: map()
  def step_range(%{executions_window: window} = state, dir, user) do
    zone = timezone(user)

    case Periods.step_target(
           window.range,
           window.anchor,
           window.date_from,
           window.date_to,
           zone,
           dir
         ) do
      {:anchor, anchor} ->
        reload(%{state | executions_window: %{window | anchor: anchor, page: 1}}, user)

      {:dates, date_from, date_to} ->
        change_dates(state, date_from, date_to, user)

      nil ->
        state
    end
  end

  @doc "A custom range's dates: read when they are valid, their errors shown else."
  @spec change_dates(map(), String.t(), String.t(), term()) :: map()
  def change_dates(%{executions_window: window} = state, date_from, date_to, user) do
    errors = FilterHelpers.validate_date_range_fields(window.errors, date_from, date_to)
    window = %{window | date_from: date_from, date_to: date_to, errors: errors}

    if errors == %{},
      do: reload(%{state | executions_window: %{window | page: 1}}, user),
      else: %{state | executions_window: window}
  end

  @doc "The window's first and last moment, as `user` reads them."
  @spec bounds(window(), term()) :: {DateTime.t(), DateTime.t()}
  def bounds(window, user) do
    DatetimeHelpers.window(
      window.range,
      window.date_from,
      window.date_to,
      timezone(user),
      nil,
      @unread_custom_minutes,
      window.anchor
    )
  end

  @doc "A page of the list; what does not read as one is ignored."
  @spec change_page(map(), String.t(), term()) :: map()
  def change_page(%{executions_window: window} = state, page, user) do
    reload(%{state | executions_window: %{window | page: parse_page(page)}}, user)
  end

  @doc "The sidebar's Refresh: the same window and page read again, as of now."
  @spec refresh(map(), term()) :: map()
  def refresh(state, user), do: reload(state, user)

  # The list read again for the window: a pick still offered stays.
  defp reload(%{executions: %{} = executions} = state, user) do
    {read, state} = read(state, user)
    ensure_pick(%{state | executions: Map.merge(executions, read)}, user)
  end

  defp reload(state, _user), do: state

  @doc """
  Opens Executions: the list read again, a step's details closed, and one
  execution picked (`ensure_pick/2`).
  """
  @spec enter(FlowState.t(), term()) :: FlowState.t()
  def enter(state, user) do
    {read, state} = read(state, user)

    executions =
      Map.merge(read, %{
        picked: kept_pick(state),
        arrived: arrived(state),
        panel: :selection,
        # As recorded or Preview, as last chosen (`FlowExecutionMode`).
        mode: kept_mode(state)
      })

    ensure_pick(%{state | details_tab: :executions, selected: nil, executions: executions}, user)
  end

  defp kept_mode(%{executions: %{mode: mode}}), do: mode
  defp kept_mode(state), do: FlowExecutionMode.default_mode(state)

  # One execution is always picked: the one held, the exchange the preview
  # shows, else the newest row. None only with nothing to pick. What is
  # previewed already is not read again.
  defp ensure_pick(%{executions: %{picked: picked} = executions} = state, user) do
    wanted =
      Enum.find([picked, previewed(state)], &(is_binary(&1) and offered?(state, &1))) ||
        first_row(state)

    cond do
      wanted == nil -> %{state | executions: %{executions | picked: nil}}
      wanted == picked -> state
      wanted == previewed(state) -> mark_picked(state, wanted)
      true -> pick(state, wanted, user)
    end
  end

  # The exchange the preview shows already is the pick: it reads as the
  # Selected execution, not as the link it came by.
  defp mark_picked(%{executions: executions} = state, id) do
    choice = if state.preview_choice == :opened, do: :selected, else: state.preview_choice
    %{state | preview_choice: choice, executions: %{executions | picked: id}}
  end

  # A pick is no link: coming back to the tab keeps what the flow came by.
  defp arrived(%{opened_exchange_id: id, executions: %{picked: id, arrived: arrived}})
       when is_binary(id),
       do: arrived

  defp arrived(state), do: state.opened_exchange_id

  @doc """
  The exchange the flow came by and the execution picked, for "Preview
  against". Without the list, or past its first read, a pick is the opened
  exchange (`pick/3`), so the link is what `arrived/1` kept.
  """
  @spec link_and_pick(FlowState.t()) :: {String.t() | nil, String.t() | nil}
  def link_and_pick(%{executions: %{arrived: arrived, picked: picked}}), do: {arrived, picked}
  def link_and_pick(state), do: {state.opened_exchange_id, nil}

  defp first_row(%{executions: %{rows: rows}}),
    do: Enum.find_value(rows, &(is_binary(&1.exchange_id) && &1.exchange_id))

  defp kept_pick(%{executions: %{picked: picked}} = state) when is_binary(picked) do
    if picked == previewed(state), do: picked
  end

  defp kept_pick(_state), do: nil

  @doc """
  Previews the exchange `id`, a row of the list or the connected one; any
  other id is ignored (it came from the browser). Previews from the
  pipeline's copy (kind `:source`) when it is the connected exchange. The
  details column stays on the tab it showed, so stepping through the list
  with the Response (or a step) selected shows each execution's; with
  nothing selected there is only the Execution panel.
  """
  @spec pick(FlowState.t(), String.t(), term()) :: FlowState.t()
  def pick(%{executions: %{}} = state, id, user) do
    if offered?(state, id) do
      source = if id == FlowState.linked_exchange_id(state), do: "source", else: "selected"

      # Another execution is shown as the last one was (`FlowExecutionMode`):
      # As recorded draws the revision it ran on, a Preview runs it through
      # the revision picked.
      state
      |> FlowState.open_exchange(id)
      |> then(
        &update_in(&1.executions, fn shown ->
          Map.merge(shown, %{picked: id, panel: kept_panel(state)})
        end)
      )
      |> FlowState.set_preview_source(source, user)
      |> FlowExecutionMode.apply_mode(user)
    else
      ignored("pick", id, state)
    end
  end

  def pick(state, id, _user), do: ignored("pick", id, state)

  # The tab a pick leaves showing: the one shown, while something is
  # selected to have a tab of its own.
  defp kept_panel(%{selected: %{}, executions: %{panel: panel}}), do: panel
  defp kept_panel(_state), do: :execution

  @doc """
  Which of the details column's two tabs shows while something is selected
  in Executions: `:selection`, its details, or `:execution`, the
  execution's panel.
  """
  @spec show_panel(FlowState.t(), String.t()) :: FlowState.t()
  def show_panel(%{executions: %{} = executions} = state, panel)
      when panel in ["selection", "execution"],
      do: %{state | executions: %{executions | panel: String.to_existing_atom(panel)}}

  def show_panel(state, _panel), do: state

  @doc "A pick on the diagram in Executions shows its details' tab."
  @spec show_selection(FlowState.t()) :: FlowState.t()
  def show_selection(%{executions: %{} = executions, selected: %{}} = state),
    do: %{state | executions: %{executions | panel: :selection}}

  def show_selection(state), do: state

  @doc """
  Connects the pipeline to the exchange `id`, a row of the list. With a
  draft open it goes in the draft, for its Save; otherwise it is written
  now. The notice says which, or that it failed (logged).
  """
  @spec connect(FlowState.t(), String.t(), term()) :: FlowState.t()
  def connect(%{executions: %{}, can_write?: true} = state, id, user) do
    if offered?(state, id),
      do: connect_exchange(state, id, user),
      else: ignored("connect", id, state)
  end

  def connect(state, id, _user), do: ignored("connect", id, state)

  @doc """
  Connects the pipeline to the exchange `id` the flow names itself (its
  last match, the exchange it was opened with) outside edit mode, as
  `connect/3` does a row: in the draft when one is open, else now.
  """
  @spec connect_exchange(FlowState.t(), String.t(), term()) :: FlowState.t()
  # Executions draws another revision (`FlowExecutionMode`): the bond is the
  # flow's own, made on it as opened (in its draft when one is open), and
  # the execution is drawn again after.
  def connect_exchange(%{executions: %{home: %{}}, can_write?: true} = state, id, user)
      when is_binary(id) do
    state
    |> FlowExecutionMode.go_home(user)
    |> connect_exchange(id, user)
    |> FlowExecutionMode.apply_mode(user)
  end

  def connect_exchange(%{can_write?: true} = state, id, user) when is_binary(id) do
    if draft?(state),
      do: connect_in_draft(state, id, user),
      else: connect_now(state, id, user)
  end

  def connect_exchange(state, id, _user), do: ignored("connect", id, state)

  # A draft the flow draws, one it does not (left on Configuration before
  # this tab stopped edit mode), and the editor's in Parallel or Text, whose session
  # the flow may not have read: a write past any of them would refuse its
  # Save as moved.
  defp draft?(state),
    do:
      state.draft != nil or state.unseen_draft? or FlowParallel.parallel?(state) or
        FlowRequestDraft.draft?(state)

  defp connect_in_draft(state, id, user) do
    state = FlowEditing.link_exchange_in_draft(state, id, user)

    if FlowState.linked_exchange_id(state) == id do
      state
      |> preview_connected(id, user)
      |> Map.put(:edit_notice, {:info, "Connected in your draft: Save keeps it."})
    else
      Logger.warning(
        "Pipeline flow: exchange #{id} not connected in the draft of #{state.pipeline.id}: " <>
          inspect(state.edit_notice)
      )

      state
    end
  end

  defp connect_now(state, id, user) do
    with {:ok, pipeline} <-
           Ash.get(Pipeline, state.pipeline.id, actor: user, tenant: state.tenant_id),
         {:ok, updated} <-
           Ash.update(pipeline, %{source_exchange_id: id},
             action: :connect_exchange,
             actor: user,
             tenant: state.tenant_id
           ) do
      %{state | pipeline: updated, drawn_from: updated}
      |> preview_connected(id, user)
      |> Map.put(:edit_notice, {:info, "Connected."})
    else
      {:error, error} ->
        Logger.error(
          "Pipeline flow: exchange #{id} not connected to pipeline #{state.pipeline.id}: " <>
            inspect(error)
        )

        %{state | edit_notice: {:error, "The exchange could not be connected."}}
    end
  end

  # The preview on the connected exchange, as `:source`: a link in a draft
  # may already have read it again (`FlowState.relink_preview/2`).
  defp preview_connected(
         %{preview_choice: :source, preview: %{exchange_id: id}} = state,
         id,
         _user
       ),
       do: pick(state, id)

  defp preview_connected(state, id, user) do
    state
    |> FlowState.set_preview_source("source", user)
    |> pick(id)
  end

  # The Executions list's pick follows a connect made there; outside that
  # tab (Configuration's Connect) the list is not read, so nothing to pick.
  defp pick(%{executions: %{} = executions} = state, id),
    do: %{state | executions: %{executions | picked: id}}

  defp pick(state, _id), do: state

  @doc "Whether the flow offers a replay at all: the viewer's role, a pipeline requests reach."
  @spec replay_offered?(FlowState.t()) :: boolean()
  def replay_offered?(state) do
    # Judged by the flow as opened: Executions may draw an earlier
    # revision of it (`FlowExecutionMode`).
    Map.get(state, :can_replay?, false) and not FlowState.new?(state) and
      not FlowHistory.opened_earlier?(state) and not FlowState.private?(state)
  end

  @doc """
  Asks the host to open the Replay dialog on the exchange `id`, which the
  browser named, so it must be one the flow offers; nil is the heading's Send
  request, which on Executions sends the picked execution's, and on another
  tab, or with none picked (or one no longer stored), opens the chooser the
  pipelines list has
  (`PipelinesLive.ReplayPicker`, read here, kept in `:replay_picker`). The
  role is read again. `take_replay/1` hands the ask over.
  """
  @spec replay(FlowState.t(), String.t() | nil, term()) :: FlowState.t()
  def replay(state, id, user) do
    cond do
      not replay_offered?(state) ->
        ignored("replay", id, state)

      is_binary(id) and not offered?(state, id) ->
        ignored("replay", id, state)

      true ->
        case TestWriteAccess.check(user, state.tenant_id) do
          :granted ->
            ask_replay(state, id, user)

          access ->
            TestWriteAccess.log_refusal("Pipeline flow replay", user, state.tenant_id, access)

            %{
              state
              | edit_notice: {:error, TestWriteAccess.refusal_message(access, "replay a request")}
            }
        end
    end
  end

  # The heading's Send request: the picked execution's exchange, else the
  # chooser. A pick counts on Executions, where it shows: the list keeps
  # it when another tab is opened, and there it would hide the chooser for
  # as long as the flow is open.
  defp ask_replay(state, nil, user) do
    picked = state.details_tab == :executions && state.executions && state.executions.picked

    case is_binary(picked) && replay_source(state, picked, user) do
      %{} = source -> asked(state, source)
      _none -> open_replay_picker(state, user)
    end
  end

  defp ask_replay(state, id, user) do
    case replay_source(state, id, user) do
      nil -> %{state | edit_notice: {:info, "That exchange is no longer stored."}}
      source -> asked(state, source)
    end
  end

  defp open_replay_picker(state, user) do
    case ReplayPicker.read(to_string(state.pipeline.id), user, state.tenant_id) do
      {:ok, picker} ->
        Map.put(state, :replay_picker, of_draft(picker, state))

      {:refused, reason} ->
        Logger.warning("Pipeline flow: Send request refused: #{reason}")
        %{state | edit_notice: {:error, "That pipeline offers no request to send."}}
    end
  end

  defp of_draft(picker, state) do
    case FlowRequestDraft.replay_summary(state) do
      nil ->
        picker

      request ->
        %{
          picker
          | pipeline: Map.put(picker.pipeline, :request_draft, request),
            request: ReplayRequest.new(state.pipeline, state.tenant_id)
        }
    end
  end

  @doc """
  The main flows a private pipeline is sent through, saved or a request's
  draft (`Intakes.DraftCalls`), for the viewer who may send; `[]` for any
  other flow, and for an earlier version of it.
  """
  @spec main_flows(FlowState.t()) :: [map()]
  def main_flows(state) do
    as_opened? =
      if FlowRequestDraft.draft?(state),
        do: FlowRequestDraft.drawn?(state),
        else: not FlowHistory.opened_earlier?(state)

    if as_opened? and Map.get(state, :can_replay?, false) and FlowState.private?(state),
      do: Map.get(state, :main_flows, []),
      else: []
  end

  @doc """
  Send through: the chooser of the main flow `id`, which must be one of
  `main_flows/1`, whose pick opens that flow's Send request, with this
  request's drafts under Run, or from the saved pipeline with Live, saying
  what of it that runs. The role is read again.
  """
  @spec send_through(FlowState.t(), String.t(), term()) :: FlowState.t()
  def send_through(state, id, user) do
    with %{id: ^id} <- Enum.find(main_flows(state), &(&1.id == id)),
         :granted <- TestWriteAccess.check(user, state.tenant_id),
         {:ok, picker} <- ReplayPicker.read(id, user, state.tenant_id) do
      from =
        case FlowRequestDraft.request_id(state) do
          nil -> %{through: %{id: to_string(state.pipeline.id)}}
          request_id -> %{run_draft: request_id}
        end

      Map.put(state, :replay_picker, update_in(picker.pipeline, &Map.merge(&1, from)))
    else
      nil ->
        ignored("send through", id, state)

      {:refused, reason} ->
        Logger.warning("Pipeline flow: Send through refused: #{reason}")
        %{state | edit_notice: {:error, "That pipeline offers no request to send."}}

      access ->
        TestWriteAccess.log_refusal("Pipeline flow send through", user, state.tenant_id, access)

        %{
          state
          | edit_notice: {:error, TestWriteAccess.refusal_message(access, "send a request")}
        }
    end
  end

  @doc "The chooser Send request opened, nil while closed."
  @spec replay_picker(FlowState.t()) :: ReplayPicker.t() | nil
  def replay_picker(state), do: Map.get(state, :replay_picker)

  @doc "Closes the chooser."
  @spec close_replay_picker(FlowState.t()) :: FlowState.t()
  def close_replay_picker(state), do: Map.delete(state, :replay_picker)

  @doc """
  A pick in the chooser (`ReplayPicker.ask/5`: it must be one the chooser
  holds, and the role is read again): the ask for the host, as `replay/3`'s.
  """
  @spec replay_pick(FlowState.t(), ReplayPicker.pick(), term()) :: FlowState.t()
  def replay_pick(state, pick, user) do
    picker =
      if replay_offered?(state) or main_flows(state) != [], do: replay_picker(state)

    case ReplayPicker.ask(picker, pick, user, state.tenant_id, who: "Pipeline flow replay") do
      {:ok, ask} -> state |> close_replay_picker() |> Map.put(:replay_asked, ask)
      {:refused, message} -> %{state | edit_notice: {:error, message}}
      :ignored -> state
    end
  end

  # An exchange goes from the store, else, connected, from the pipeline's copy.
  defp replay_source(state, id, user) do
    cond do
      stored?(state, id, user) ->
        %{exchange_id: id}

      id == FlowState.linked_exchange_id(state) and copy_kept?(state, id, user) ->
        %{
          copy: %{
            pipeline_id: to_string(state.pipeline.id),
            exchange_id: id,
            direction: ReplayRequest.direction(state.pipeline, state.tenant_id)
          }
        }

      true ->
        nil
    end
  end

  defp copy_kept?(state, id, user) do
    match?(
      {{:ok, _copy}, _at},
      PreviewSetup.linked_copy(to_string(state.pipeline.id), id, user, state.tenant_id)
    )
  end

  defp asked(state, source) do
    ask =
      Map.merge(source, %{
        pipeline: %{
          id: to_string(state.pipeline.id),
          name: state.pipeline.name,
          revision: Map.get(state.pipeline, :revision),
          request_draft: FlowRequestDraft.replay_summary(state)
        }
      })

    Map.put(state, :replay_asked, ask)
  end

  defp stored?(state, id, user) do
    HttpExchange
    |> Ash.Query.filter(id == ^id and id >= ^TrafficQuery.id_floor_for(id))
    |> Ash.Query.select([:id])
    |> Ash.read_one(actor: user, tenant: state.tenant_id, timeout: @read_ms)
    |> case do
      {:ok, exchange} ->
        exchange != nil

      {:error, error} ->
        Logger.error("Pipeline flow: exchange #{id} not read for a replay: #{inspect(error)}")
        false
    end
  end

  @doc "The replay asked for since the last call, for the host: `{state, ask | nil}`."
  @spec take_replay(FlowState.t()) :: {FlowState.t(), map() | nil}
  def take_replay(state) do
    {ask, state} = Map.pop(state, :replay_asked)
    {state, ask}
  end

  @doc "The exchange the preview shows, if any: its row is the marked one."
  @spec previewed(FlowState.t()) :: String.t() | nil
  def previewed(%{preview: %{exchange_id: id}}), do: id
  def previewed(_state), do: nil

  @doc """
  The exchange open on arriving at the tab, else the connected one, when the
  list does not hold it, for the row pinned over the list: `%{exchange_id,
  at, connected?}`, `at` read off its id, `connected?` whether it is the
  connected exchange rather than only the one the flow was opened with (a
  caller's flow, a traffic row). Nil otherwise.
  """
  @spec pinned(FlowState.t()) ::
          %{exchange_id: String.t(), at: DateTime.t() | nil, connected?: boolean()} | nil
  def pinned(%{executions: %{rows: rows}} = state) do
    linked = FlowState.linked_exchange_id(state)

    [state.executions.arrived, linked]
    |> Enum.find(&(is_binary(&1) and not Enum.any?(rows, fn row -> row.exchange_id == &1 end)))
    |> case do
      nil -> nil
      id -> %{exchange_id: id, at: exchange_time(id), connected?: id == linked}
    end
  end

  @doc """
  The execution the panel describes: the picked row, or for the pinned
  exchange what the preview read of it, from the copy once it is gone.
  Nil with nothing picked, or a preview since moved to another exchange.
  """
  @spec shown(FlowState.t()) :: row() | nil
  def shown(%{executions: %{picked: nil}}), do: nil

  def shown(%{executions: %{picked: id, rows: rows}} = state) do
    # "Preview against" may have moved the preview off the pick since.
    if id == previewed(state),
      do: Enum.find(rows, &(&1.exchange_id == id)) || from_preview(state, id)
  end

  defp from_preview(%{preview: %{exchange_id: id} = preview} = state, id) do
    exchange = preview_exchange(preview)
    pipeline_id = to_string(state.pipeline.id)

    case Enum.find(preview.executions, &(to_string(&1.pipeline_id) == pipeline_id)) do
      # A called pipeline's run is not among the exchange's executions
      # (`ExchangeExecutions` leaves called rows out): it is in the calling
      # step's entry, which recorded the revision it ran at.
      nil ->
        %{
          blank(id)
          | status: preview_status(preview, exchange),
            replay_of: replay_of(exchange),
            revision: FlowState.called_revision(preview.executions, pipeline_id)
        }
        |> Map.merge(exchange_fields(exchange))

      execution ->
        row(execution, %{
          status: preview_status(preview, exchange),
          replay_of: replay_of(exchange)
        })
    end
  end

  defp from_preview(_state, id), do: blank(id)

  defp preview_status(%{exchange: :gone}, nil), do: :gone
  defp preview_status(_preview, nil), do: nil
  defp preview_status(_preview, exchange), do: Map.get(exchange, :status_code)

  defp preview_exchange(%{exchange: %{} = exchange}), do: exchange
  defp preview_exchange(%{setup: %{exchange: {:ok, %{} = exchange}}}), do: exchange
  defp preview_exchange(_preview), do: nil

  defp exchange_fields(nil), do: %{}

  defp exchange_fields(exchange) do
    %{method: Map.get(exchange, :method), path: path(Map.get(exchange, :url))}
  end

  defp blank(exchange_id) do
    %{
      id: nil,
      exchange_id: exchange_id,
      at: exchange_time(exchange_id),
      method: nil,
      path: nil,
      revision: nil,
      draft_run?: false,
      time_us: nil,
      success?: nil,
      error: nil,
      status: nil,
      replay_of: nil,
      async_run: nil,
      consumed: nil
    }
  end

  @doc """
  Whether the flow offers the exchange `id`: a row of the list, the connected
  exchange, or what was picked before the range or the page moved it off the
  list.
  """
  @spec offered?(FlowState.t(), String.t()) :: boolean()
  def offered?(%{executions: %{} = executions} = state, id) do
    id in [FlowState.linked_exchange_id(state), executions.arrived] or
      Enum.any?(executions.rows, &(&1.exchange_id == id))
  end

  def offered?(state, id), do: id == FlowState.linked_exchange_id(state)

  defp ignored(what, id, state) do
    Logger.warning(
      "Pipeline flow: ignored the #{what} of exchange #{inspect(id)} on #{state.pipeline.id}"
    )

    state
  end

  # The window's page, newest first, each row with the status of its
  # exchange. A page past the end shows the last one, in the window it gives
  # back. A failed read is logged, and an empty list says so in the notice.
  defp read(state, user) do
    window = state.executions_window

    {from, to} = bounds(window, user)

    {capped_from, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from,
        to,
        [table: "pipeline_executions", active_filter_count: 1],
        state.tenant_id
      )

    query =
      state
      |> window_query(DatetimeHelpers.id_bounds({capped_from, to}))
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.select([
        :id,
        :exchange_id,
        :inserted_at,
        :method,
        :original_url,
        :pipeline_revision,
        :execution_time_us,
        :success,
        :error_message
      ])
      |> Ash.Query.load([:async_by, :consumed, :draft_run])
      |> Ash.Query.offset((window.page - 1) * @per_page)
      |> Ash.Query.limit(@per_page + 1)

    empty = %{
      rows: [],
      has_next?: false,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    }

    case Ash.read(query, actor: user, tenant: state.tenant_id, timeout: @read_ms) do
      {:ok, []} when window.page > 1 ->
        last = last_page(state, {capped_from, to}, user)

        if last < window.page,
          do: read(%{state | executions_window: %{window | page: last}}, user),
          else: {empty, state}

      {:ok, executions} ->
        {shown, has_next?} = PaginationHelpers.sentinel_pagination(executions, @per_page)
        rows = rows(shown, to_string(state.pipeline.id), state.tenant_id, user)

        {%{empty | rows: rows, has_next?: has_next?}, state}

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the executions of pipeline #{state.pipeline.id} not read: " <>
            inspect(error)
        )

        {empty, %{state | edit_notice: {:error, read_failed(error)}}}
    end
  end

  defp read_failed(%Ash.Error.Invalid{errors: errors}) do
    if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)),
      do: "The executions took too long to read. Try a shorter time range.",
      else: "The executions could not be read."
  end

  defp read_failed(_error), do: "The executions could not be read."

  defp window_query(state, {from_id, to_id}) do
    pipeline_id = to_string(state.pipeline.id)

    PipelineExecution
    |> Ash.Query.for_read(:executions_in_window, %{
      tenant_id: state.tenant_id,
      from_id: from_id,
      to_id: to_id
    })
    |> Ash.Query.filter(pipeline_id == ^pipeline_id)
  end

  # The last page holding a row, or 1: no total is kept, so only a page past
  # the end pays for this.
  defp last_page(state, bounds, user) do
    query = window_query(state, DatetimeHelpers.id_bounds(bounds))

    case Ash.count(query, actor: user, tenant: state.tenant_id, timeout: @read_ms) do
      {:ok, count} ->
        max(ceil(count / @per_page), 1)

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the executions of pipeline #{state.pipeline.id} not counted: " <>
            inspect(error)
        )

        1
    end
  end

  @doc "The rows of `executions`, each with its exchange's status and replay mark."
  @spec rows([struct()], String.t(), String.t(), term()) :: [row()]
  def rows(executions, pipeline_id, tenant_id, user) do
    read = exchanges(executions, pipeline_id, tenant_id, user)
    Enum.map(executions, &row(&1, exchange_facts(&1, read)))
  end

  defp row(execution, %{status: status, replay_of: replay_of}) do
    %{
      id: to_string(execution.id),
      exchange_id: execution.exchange_id,
      at: execution.inserted_at,
      method: execution.method,
      path: path(execution.original_url),
      revision: execution.pipeline_revision,
      draft_run?: PipelineExecution.draft_run?(execution),
      time_us: execution.execution_time_us,
      success?: execution.success,
      error: execution.error_message,
      status: status,
      replay_of: replay_of,
      async_run: async_run(execution),
      consumed: PipelineExecution.consumed(execution)
    }
  end

  # An inline Async scope's run (`PipelineExecution.async_by/1`): its step
  # and the exchange that started it.
  defp async_run(execution) do
    if PipelineExecution.async_run?(execution) do
      %{
        step_id: PipelineExecution.async_field(execution, :step_id),
        started_by: PipelineExecution.async_field(execution, :exchange_id)
      }
    end
  end

  @no_facts %{status: nil, replay_of: nil}

  defp exchange_facts(%{exchange_id: nil}, _read), do: @no_facts
  defp exchange_facts(_execution, nil), do: @no_facts

  defp exchange_facts(%{exchange_id: id}, read),
    do: Map.get(read, id, %{status: :gone, replay_of: nil})

  defp replay_of(%{metadata: %{"replay_of" => id}}) when is_binary(id), do: id
  defp replay_of(_exchange), do: nil

  # The status code and replay mark of the shown exchanges, by exchange id,
  # in one query from the oldest; nil when they could not be read, so that no
  # row claims its exchange is gone.
  defp exchanges(executions, pipeline_id, tenant_id, user) do
    case executions |> Enum.map(& &1.exchange_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        HttpExchange
        |> Ash.Query.filter(id in ^ids and id >= ^TrafficQuery.id_floor_for(Enum.min(ids)))
        |> Ash.Query.select([:id, :status_code, :metadata])
        |> Ash.read(actor: user, tenant: tenant_id)
        |> case do
          {:ok, exchanges} ->
            Map.new(exchanges, &{&1.id, %{status: &1.status_code, replay_of: replay_of(&1)}})

          {:error, error} ->
            Logger.error(
              "Pipeline flow: the status codes of #{length(ids)} exchanges of pipeline " <>
                "#{pipeline_id} not read: #{inspect(error)}"
            )

            nil
        end
    end
  end

  # The path alone: the query can hold what the viewer's masking hides.
  defp path(url) when is_binary(url), do: URI.parse(url).path || "/"
  defp path(_none), do: nil

  # An id from the pipeline need not be a UUIDv7 (`TrafficQuery.id_floor_for/2`
  # says why this can raise).
  @doc "When an exchange was recorded, read off its id; nil for an id that does not say."
  @spec exchange_time(String.t()) :: DateTime.t() | nil
  def exchange_time(id) do
    case UUIDv7.to_datetime(id) do
      {:ok, at} -> at
      {:error, _not_v7} -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
