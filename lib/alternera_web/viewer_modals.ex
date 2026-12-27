defmodule AlterneraWeb.ViewerModals do
  @moduledoc """
  The modals whose open state is kept in the page's URL (spec 066).

  A viewer modal shows one thing that already exists: the trace of an
  exchange, say. It keeps the id of that thing in a query parameter of its
  own, so a reload, a server restart or a LiveView remount opens it again,
  Back closes it, and a link can open it. Create forms and confirmations are
  never viewer modals: a link must not open a dialog that asks to confirm a
  change, and an empty form is not worth restoring (FR-002). The Replay modal
  opens on an exchange but is a form the user edits and sends from, so it is
  not one either.

  This list is the one source for two readers:

    * `AlterneraWeb.Live.Hooks.AssistantHook` names the open modal in
      the assistant's page context (`Alternera.Assistant.PageContext`
      `modal` and `modal_id`), read on the server from the URL.
    * `AlterneraWeb.Assistant.AppLinks` accepts each parameter on its
      page, so the assistant can link straight to an open modal.

  Each entry names the LiveView and live action that own the parameter, the
  parameter, the modal's name in the context, and what the id names
  (`:subject`). The page itself opens and closes the modal from the
  parameter (`AlterneraWeb.Live.Shared.ViewerModalParam`); this module
  only says which parameters there are. `trace`, `pipeline_executions` and
  `execution_id` are links in only: the page asks for the thing's Workbench
  tab and takes the parameter out of its URL again, so the assistant hears of
  the tab from the Workbench, not of a modal. One entry, the test version
  history, is a route of its own (`/tests/:id/history`): its id is a path
  parameter (`path_param`), the route already opens it on a reload, and
  only the assistant reads the entry.

  Values are checked as `PageContext.new/1` checks them: an id-like string,
  so no rendered content can ride along.
  """

  alias AlterneraWeb.PipelinesLive
  alias AlterneraWeb.ProxyMonitorLive
  alias AlterneraWeb.SearchLive
  alias AlterneraWeb.TenantShowLive
  alias AlterneraWeb.TestsLive

  @type entry :: %{
          required(:view) => module(),
          required(:action) => atom(),
          required(:name) => atom(),
          required(:subject) => atom(),
          optional(:param) => String.t(),
          optional(:path_param) => String.t()
        }

  @entries [
    # `trace` holds the exchange the trace was opened from, not the trace
    # id: a trace is read within 60 minutes of an exchange
    # (`Alternera.Proxy.ExchangeTrace.members/3`), and a trace id on its
    # own carries no time.
    %{view: ProxyMonitorLive, action: :index, param: "trace", name: :trace, subject: :exchange},
    %{
      view: ProxyMonitorLive,
      action: :index,
      param: "pipeline_executions",
      name: :pipeline_executions,
      subject: :exchange
    },
    %{
      view: SearchLive,
      action: :index,
      param: "pipeline_executions",
      name: :pipeline_executions,
      subject: :exchange
    },
    %{
      view: PipelinesLive.Index,
      action: :index,
      param: "pipeline_executions",
      name: :pipeline_executions,
      subject: :exchange
    },
    # The name the tests page has long read for a link from an exchange's
    # details ("View Test Execution").
    %{
      view: TestsLive,
      action: :index,
      param: "execution_id",
      name: :test_execution,
      subject: :test_execution
    },
    %{
      view: TestsLive,
      action: :history,
      path_param: "id",
      name: :test_history,
      subject: :test
    },
    %{
      view: TenantShowLive,
      action: :show,
      param: "certificate",
      name: :certificate,
      subject: :certificate
    },
    %{
      view: TenantShowLive,
      action: :show,
      param: "ca_certificate",
      name: :ca_certificate,
      subject: :ca_certificate
    }
  ]

  @id_like ~r/\A[\w:.\-]{1,80}\z/u

  @doc "Every viewer modal."
  @spec all() :: [entry()]
  def all, do: @entries

  @doc "The viewer modals of the LiveView `view` at live action `action`."
  @spec for_route(module() | nil, atom() | nil) :: [entry()]
  def for_route(view, action),
    do: Enum.filter(@entries, &(&1.view == view and &1.action == action))

  @doc "The query parameters of the viewer modals at `view` and `action`."
  @spec params_for_route(module() | nil, atom() | nil) :: [String.t()]
  def params_for_route(view, action) do
    for %{param: param} <- for_route(view, action), do: param
  end

  @doc """
  The viewer modal `params` say is open at `view` and `action`, as
  `{name, id}`, or `nil`: the first of the route's modals whose parameter
  holds an id-like value.
  """
  @spec from_params(module() | nil, atom() | nil, map()) :: {atom(), String.t()} | nil
  def from_params(view, action, params) when is_map(params) do
    Enum.find_value(for_route(view, action), fn entry ->
      key = Map.get(entry, :param) || Map.fetch!(entry, :path_param)

      case Map.get(params, key) do
        value when is_binary(value) -> if Regex.match?(@id_like, value), do: {entry.name, value}
        _absent -> nil
      end
    end)
  end
end
