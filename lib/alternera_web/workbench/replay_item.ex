defmodule AlterneraWeb.Workbench.ReplayItem do
  @moduledoc """
  The Replay screen (`Components.ReplayModal`) as a Workbench item
  (`AlterneraWeb.Workbench.Item`). Every Replay and Send request opens
  here; `key_for/1` turns a page's ask
  (`PipelinesLive.ReplayHost`) into one of the keys:

    * `"replay:<exchange id>"`: a stored exchange;
    * `"replay:<exchange id>?pipeline=<pipeline id>"`: the same, from a
      pipeline's pages;
    * `"replay:copy:<exchange id>?pipeline=<pipeline id>"`: the pipeline's
      stored copy of its connected exchange;
    * `"replay:new?pipeline=<pipeline id>"`: **New request** on the pipeline;
    * `"replay:example:<example id>"`: an API example's **Try** from the API
      view, and `"replay:example:<example id>?pipeline=<pipeline id>"` from
      a pipeline's pages (`ReplayRequest.read_example/4`, read as the user);
    * `"replay:saved:<saved request id>"`: a saved request
      (`Testing.SavedRequest`), titled by its name, with the tenant's
      Simulator on.

  A key about a pipeline may end in `&request_draft=<request id>`, for the
  request's draft of it, or in `&run_draft=<request id>`: the pipeline itself,
  with that request's drafts of the pipelines it calls picked under Run, or in
  `&through=<pipeline id>`: with Live picked, opened from that private
  pipeline, of which the form says what runs (`FlowExecutions.send_through/3`).

  A key says all a reload needs, and nothing the browser could lie about: the
  pipeline's name and revision, whether a draft of it is open, a copy's
  direction and a new request's method and URL are read again in `load/2`
  (`ReplayRequest`), as the role that may replay is (`TestWriteAccess`). The
  pipeline's name and revision are read again too when it is saved anywhere
  (`{:pipeline_changed, …}`, which the Workbench gives every tab). A
  refused role, an exchange that cannot be read or replayed, a pipeline that
  cannot be read or that no request reaches, and a copy no longer kept open
  nothing; the Workbench logs the reason.

  An open tab answers its key again, so a second Replay of the same thing
  selects it with its edits. The same exchange opened from the Monitor and
  from a pipeline are two tabs: only the second speaks of the pipeline.

  The tab's state is what `load/2` read, plus what lets the work outlive the
  component, which goes when another tab is selected (`ReplayModal`, "In the
  Workbench"): `session`, what the component last kept, and `inbox`, the
  results of a send or a look for its run that came since. A reload reads the
  request again as it was opened; edits and the response stay in the process
  and are not stored in the browser, where a masked value does not belong.

  The frame gives the heading, the tab and Close, which closes the tab with
  its edits, as the dialog's did. The pipeline's name and what the request
  came from stand at the top of the body. The footer has nothing of its own.

  A viewer as far as the frame goes: `size="full"` like every tab, centred
  alone and pinned from the second tab, so it does not pin the frame itself.
  Its columns scroll on their own, so `app.css` gives the frame all the height
  it may have (`data-replay-fill`), as a split does.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  import AlterneraWeb.Components.HttpExchangeComponents,
    only: [display_url: 1, replayable_exchange?: 1]

  require Logger

  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.DraftCalls
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Proxy.HttpExchange
  alias Alternera.TenantFeatures
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.PreviewSetup
  alias AlterneraWeb.PipelinesLive.ReplayHost
  alias AlterneraWeb.PipelinesLive.ReplayRequest
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench

  @doc "The tab's key for a page's ask (`ReplayHost.t:ask/0`)."
  @spec key_for(map()) :: String.t()
  def key_for(%{pipeline: %{request_draft: %{id: request_id}} = pipeline} = ask) do
    key = key_for(%{ask | pipeline: Map.delete(pipeline, :request_draft)})
    key <> "&request_draft=" <> request_id
  end

  def key_for(%{pipeline: %{run_draft: request_id} = pipeline} = ask)
      when is_binary(request_id) do
    key = key_for(%{ask | pipeline: Map.delete(pipeline, :run_draft)})
    key <> "&run_draft=" <> request_id
  end

  def key_for(%{pipeline: %{through: %{id: through_id}} = pipeline} = ask) do
    key = key_for(%{ask | pipeline: Map.delete(pipeline, :through)})
    key <> "&through=" <> through_id
  end

  def key_for(%{example: %{example_id: example_id}, pipeline: %{id: pipeline_id}}),
    do: "replay:example:#{example_id}?pipeline=#{pipeline_id}"

  def key_for(%{example: %{example_id: example_id}}), do: "replay:example:#{example_id}"

  def key_for(%{request: _request, pipeline: %{id: pipeline_id}}),
    do: "replay:new?pipeline=#{pipeline_id}"

  def key_for(%{copy: %{pipeline_id: pipeline_id, exchange_id: exchange_id}}),
    do: "replay:copy:#{exchange_id}?pipeline=#{pipeline_id}"

  def key_for(%{exchange_id: exchange_id, pipeline: %{id: pipeline_id}}),
    do: "replay:#{exchange_id}?pipeline=#{pipeline_id}"

  def key_for(%{exchange_id: exchange_id}), do: "replay:#{exchange_id}"
  def key_for(%{saved: saved_id}), do: "replay:saved:#{saved_id}"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "replay"

  @impl AlterneraWeb.Workbench.Item
  def valid_id?(id) do
    case split_draft(id) do
      {id, nil} -> parse_id(id) != :error
      {id, {_kind, of_id}} -> uuid?(of_id) and match?({_source, "" <> _}, parse_id(id))
    end
  end

  # What follows a pipeline's id: the request whose draft of it the tab is
  # (`:of`), or whose drafts it runs (`:run`), or the private pipeline it was
  # opened from (`:through`).
  defp split_draft(id) do
    case Regex.run(~r/\A(.*?)&(request_draft|run_draft|through)=(.*)\z/s, id) do
      [_all, id, "request_draft", request_id] -> {id, {:of, request_id}}
      [_all, id, "run_draft", request_id] -> {id, {:run, request_id}}
      [_all, id, "through", through_id] -> {id, {:through, through_id}}
      nil -> {id, nil}
    end
  end

  # What an id asks for: `{source, pipeline id or nil}`.
  defp parse_id(id) do
    case String.split(id, "?pipeline=", parts: 2) do
      ["new", pipeline_id] -> checked({:request, nil}, pipeline_id)
      ["example:" <> example_id, pipeline_id] -> checked({:example, example_id}, pipeline_id)
      ["example:" <> example_id] -> checked({:example, example_id}, nil)
      ["copy:" <> exchange_id, pipeline_id] -> checked({:copy, exchange_id}, pipeline_id)
      ["saved:" <> saved_id] -> checked({:saved, saved_id}, nil)
      [exchange_id, pipeline_id] -> checked({:exchange, exchange_id}, pipeline_id)
      [exchange_id] -> checked({:exchange, exchange_id}, nil)
    end
  end

  # A new request has no exchange, a plain exchange, an example or a saved
  # request no pipeline needed; a copy has both.
  defp checked({kind, exchange_id} = source, pipeline_id) do
    exchange? = kind == :request or uuid?(exchange_id)

    pipeline? =
      uuid?(pipeline_id) or (kind in [:exchange, :example, :saved] and is_nil(pipeline_id))

    if exchange? and pipeline?, do: {source, pipeline_id}, else: :error
  end

  defp uuid?(id), do: is_binary(id) and match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraWeb.Workbench.Item
  def path(id) do
    {id, draft} = split_draft(id)
    {source, pipeline_id} = parse_id(id)

    path =
      case source do
        {:request, nil} -> "/replay/new"
        {:exchange, exchange_id} -> "/replay/#{exchange_id}"
        {kind, of_id} -> "/replay/#{kind}/#{of_id}"
      end

    {path, [pipeline: pipeline_id] ++ draft_query(draft)}
  end

  defp draft_query(nil), do: []
  defp draft_query({:of, request_id}), do: [request_draft: request_id]
  defp draft_query({:run, request_id}), do: [run_draft: request_id]
  defp draft_query({:through, pipeline_id}), do: [through: pipeline_id]

  @impl AlterneraWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    {id, draft} = split_draft(id)
    {source, pipeline_id} = parse_id(id)

    with :ok <- may_replay(user, tenant_id),
         {:ok, pipeline} <- read_pipeline(pipeline_id, user, tenant_id),
         {:ok, pipeline} <- read_draft(pipeline, draft, user),
         {:ok, through} <- read_through(draft, user, tenant_id),
         {:ok, opened} <- read_source(source, pipeline, user, tenant_id) do
      {:ok,
       Map.merge(opened, %{
         pipeline: pipeline && summary(pipeline, draft, through),
         draft_key: draft_key(pipeline),
         draft?: draft?(draft_key(pipeline), tenant_id),
         session: nil,
         inbox: [],
         # Counted up when any pipeline is saved, for the ones a request can
         # be prepared by, and with a release for what the private pipeline it
         # was opened from runs as.
         pipelines_rev: 0
       })}
    end
  end

  # The dialog refuses on the screen; here nothing opens.
  defp may_replay(user, tenant_id) do
    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :ok

      access ->
        TestWriteAccess.log_refusal("Workbench.ReplayItem", user, tenant_id, access)
        {:error, "the user may not replay in tenant #{tenant_id} (#{access})"}
    end
  end

  @doc """
  The pipeline `id` as `user` reads it in `tenant_id` (`{:ok, nil}` for no
  id), refused when it is private: `{:error, reason}` for the log.
  """
  @spec read_pipeline(String.t() | nil, term(), String.t()) ::
          {:ok, Pipeline.t() | nil} | {:error, String.t()}
  def read_pipeline(nil, _user, _tenant_id), do: {:ok, nil}

  def read_pipeline(id, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} ->
        if Private.private?(pipeline),
          do: {:error, "pipeline #{id} is private, so no request reaches it"},
          else: {:ok, pipeline}

      {:error, error} ->
        {:error, "pipeline #{id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_draft(pipeline, nil, _user), do: {:ok, pipeline}
  defp read_draft(pipeline, {:through, _id}, _user), do: {:ok, pipeline}

  # Refused when the pipeline reaches none of its drafts (any more).
  defp read_draft(pipeline, {:run, request_id}, user) do
    with {:ok, offers} <- DraftCalls.offers(to_string(pipeline.id), nil, user, pipeline.tenant_id) do
      if Enum.any?(offers, &(&1.id == request_id)),
        do: {:ok, pipeline},
        else: {:error, "pipeline #{pipeline.id} runs no draft of request #{request_id}"}
    end
  end

  defp read_draft(pipeline, {:of, request_id}, user) do
    with {:ok, draft} <- FlowRequestDraft.lay_over(pipeline, request_id, user),
         true <- FlowRequestDraft.open?(draft) do
      {:ok, draft}
    else
      false -> {:error, "request #{request_id} is closed, so its draft runs nothing"}
      {:error, reason} -> {:error, "no draft of request #{request_id}: #{inspect(reason)}"}
    end
  end

  # The private pipeline it was opened from, nil for none.
  defp read_through({:through, id}, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, %{id: to_string(pipeline.id), name: pipeline.name, revision: pipeline.revision}}

      {:error, error} ->
        {:error, "pipeline #{id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_through(_draft_or_none, _user, _tenant_id), do: {:ok, nil}

  defp read_source({:exchange, id}, _pipeline, user, tenant_id) do
    case Ash.get(HttpExchange, id, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        if replayable_exchange?(exchange),
          do: {:ok, opened(exchange, [open_exchange: id], "Replay")},
          else: {:error, "exchange #{id} cannot be replayed"}

      {:error, error} ->
        {:error, "not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_source({:copy, id}, pipeline, user, tenant_id) do
    pipeline_id = to_string(pipeline.id)

    case PreviewSetup.linked_copy(pipeline_id, id, user, tenant_id) do
      {{:ok, copy}, _at} ->
        ask = %{
          pipeline_id: pipeline_id,
          exchange_id: id,
          direction: ReplayRequest.direction(pipeline, tenant_id)
        }

        {:ok, opened(copy, [open_copy: ask], "Replay")}

      {:gone, nil} ->
        {:error, "pipeline #{pipeline_id} keeps no copy of exchange #{id}"}
    end
  end

  defp read_source({:request, nil}, pipeline, _user, tenant_id) do
    label = "New request · #{pipeline.name}"

    {:ok,
     %{
       title: label,
       heading: label,
       opening: [open_request: ReplayRequest.new(pipeline, tenant_id)]
     }}
  end

  defp read_source({:example, id}, pipeline, user, tenant_id) do
    with {:ok, request} <- ReplayRequest.read_example(id, pipeline, user, tenant_id) do
      label = "Try · #{request.example.operation} #{request.example.key}"
      {:ok, %{title: label, heading: label, opening: [open_request: request]}}
    end
  end

  # Named by its name alone: the content is the component's to read.
  defp read_source({:saved, id}, _pipeline, user, tenant_id) do
    if ReplayPrepared.simulator?(tenant_id) do
      with {:ok, saved} <- ReplaySaved.get(id, user, tenant_id) do
        label = saved_label(saved.name)
        {:ok, %{title: label, heading: label, opening: [open_saved: id]}}
      end
    else
      {:error, {:turned_off, TenantFeatures.get(:simulator).name}}
    end
  end

  defp saved_label(name), do: "Replay · #{name}"

  # The URL is drawn without its query, which masking could hide.
  defp opened(record, opening, word) do
    url = display_url(record.url || "")

    path =
      case URI.parse(url) do
        %URI{path: path} when path not in [nil, ""] -> path
        _no_path -> "/"
      end

    %{
      title: "#{word} · #{record.method} #{path}",
      heading: "#{word} · #{record.method} #{url}",
      opening: opening
    }
  end

  defp summary(pipeline, draft, through) do
    run_draft =
      case draft do
        {:run, request_id} -> request_id
        _its_own_or_none -> nil
      end

    %{
      through: through,
      run_draft: run_draft,
      id: to_string(pipeline.id),
      name: pipeline.name,
      revision: pipeline.revision,
      request_draft: FlowRequestDraft.replay_summary(pipeline)
    }
  end

  # The editing draft that holds what is not saved yet: the pipeline's, or a
  # request's draft's own.
  defp draft_key(nil), do: nil

  defp draft_key(pipeline) do
    {_tenant, kind, id} = FlowRequestDraft.key(pipeline)
    {kind, id}
  end

  defp draft?(nil, _tenant_id), do: false
  defp draft?({kind, id}, tenant_id), do: tenant_id |> Sessions.drafts(kind) |> Map.has_key?(id)

  @impl AlterneraWeb.Workbench.Item
  def title(%{title: title}), do: title

  @impl AlterneraWeb.Workbench.Item
  def heading(%{heading: heading}), do: heading

  @impl AlterneraWeb.Workbench.Item
  def actions(assigns) do
    ~H""
  end

  # What the component kept, and what its tasks finished. A result stays in
  # the inbox until a session no longer waits for it, which is when the
  # component has taken it (it can be drawn only later).
  @impl AlterneraWeb.Workbench.Item
  def handle_info({ReplayModal, :kept, session}, %{state: state}, _ctx) do
    inbox = Enum.filter(state.inbox, &ReplayModal.awaited?(session, &1))
    {:ok, renamed(%{state | session: session, inbox: inbox}), []}
  end

  def handle_info({ReplayModal, :finished, name, ref, result}, %{state: state}, _ctx),
    do: {:ok, %{state | inbox: state.inbox ++ [{name, ref, result}]}, []}

  # The pipeline saved, by anyone: the name and revision the request column
  # names ("Runs saved revision 3.") are read again. A pipeline that can no
  # longer be read keeps what the tab last showed; a send says the rest. It
  # may be the one that prepares the request too, once it is made private. So
  # is the private pipeline the tab was opened from.
  def handle_info(
        {:pipeline_changed, tenant_id, id, _meta},
        %{state: %{pipeline: %{id: pipeline_id} = pipeline} = state},
        ctx
      ) do
    read =
      if to_string(id) in [pipeline_id, pipeline.through && pipeline.through.id],
        do: read_again(state, tenant_id, ctx),
        else: :unhandled

    case read do
      {:ok, state, []} -> with :unhandled <- reread_pipelines(state), do: {:ok, state, []}
      :unhandled -> reread_pipelines(state)
    end
  end

  def handle_info(
        {:pipeline_changed, tenant_id, _id, _meta},
        %{tenant_id: tenant_id} = tab,
        _ctx
      ),
      do: reread_pipelines(tab.state)

  # What is live changed.
  def handle_info(
        {:pipelines_released, tenant_id},
        %{tenant_id: tenant_id, state: %{pipeline: %{through: %{}}} = state},
        _ctx
      ),
      do: reread_pipelines(state)

  # The request's draft the tab sends to, saved: it has no unsaved changes
  # any more, or others.
  def handle_info(
        {:request_draft_changed, tenant_id, id, _meta},
        %{state: %{draft_key: {:request_draft, draft_id}} = state},
        ctx
      ) do
    if to_string(id) == draft_id,
      do: read_again(state, tenant_id, ctx),
      else: :unhandled
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  # A saved request's tab follows its name.
  defp renamed(%{opening: [open_saved: _id], session: %{saved: %{name: name}}} = state),
    do: %{state | title: saved_label(name), heading: saved_label(name)}

  defp renamed(state), do: state

  # The private pipeline it may be prepared by, saved in another tab: the
  # component reads the list, and makes the preview, again. A save or release
  # of any pipeline may change what a send through the main flow reaches.
  defp reread_pipelines(%{session: %{request_mode: :prepared}} = state), do: count_up(state)
  defp reread_pipelines(%{pipeline: %{through: %{}}} = state), do: count_up(state)
  defp reread_pipelines(_state), do: :unhandled

  defp count_up(state), do: {:ok, %{state | pipelines_rev: state.pipelines_rev + 1}, []}

  defp read_again(%{pipeline: %{id: pipeline_id}} = state, tenant_id, ctx) do
    draft =
      case state.pipeline do
        %{request_draft: %{id: request_id}} -> {:of, request_id}
        %{run_draft: request_id} when is_binary(request_id) -> {:run, request_id}
        %{through: %{id: id}} -> {:through, id}
        _none -> nil
      end

    with {:ok, pipeline} <- read_pipeline(pipeline_id, ctx.current_user, tenant_id),
         {:ok, pipeline} <- read_draft(pipeline, draft, ctx.current_user),
         {:ok, through} <- read_through(draft, ctx.current_user, tenant_id) do
      key = draft_key(pipeline)

      {:ok,
       %{
         state
         | pipeline: summary(pipeline, draft, through),
           draft_key: key,
           draft?: draft?(key, tenant_id)
       }, []}
    else
      {:error, reason} ->
        Logger.warning("Workbench.ReplayItem kept pipeline #{pipeline_id} as shown: #{reason}")
        :unhandled
    end
  end

  # ---- Component -----------------------------------------------------------

  # The masking is read each time the tab is drawn, as a page's is at mount:
  # the component remasks what it kept for a viewer who lost the permission.
  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:pane, assigns[:pane] || 0)
      |> assign(:state, tab.state)
      |> assign(:current_user, user)
      |> assign(:tenant_id, tab.tenant_id)
      |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))
      |> assign_new(:masking, fn -> ReplayHost.attrs(%{}, user, tab.tenant_id) end)
      |> read_draft_again(tab)

    {:ok, socket}
  end

  # Whether there are unsaved changes, read when the tab is opened on the
  # screen and when it hears of a save: an edit in another tab tells this one
  # nothing.
  defp read_draft_again(socket, %{state: state} = tab) do
    drawn = {state.pipeline, state.draft_key, state.draft?}

    if socket.assigns[:drawn_for] == drawn,
      do: socket,
      else:
        assign(socket,
          draft?: draft?(state.draft_key, tab.tenant_id),
          through_draft?: through_draft?(state.pipeline, tab.tenant_id),
          drawn_for: drawn
        )
  end

  defp through_draft?(%{through: %{id: id}}, tenant_id), do: draft?({:pipeline, id}, tenant_id)
  defp through_draft?(_opened_from_none, _tenant_id), do: false

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div
      id={Workbench.item_dom_id(@key, @pane)}
      data-workbench-item={@key}
      data-place-private
      class="h-full min-h-0"
    >
      <.live_component
        module={ReplayModal}
        id={Workbench.item_dom_id(@key, @pane) <> "-replay"}
        embedded={@key}
        dom_prefix={@dom_prefix}
        current_user={@current_user}
        tenant_id={@tenant_id}
        tenant_admin={@masking.tenant_admin}
        masking_enabled={@masking.masking_enabled}
        masking_permitted={@masking.masking_permitted}
        mask_headers={@masking.mask_headers}
        mask_query_params={@masking.mask_query_params}
        pipeline={@state.pipeline}
        draft?={@draft?}
        through_draft?={@through_draft?}
        opening={@state.opening}
        session={@state.session}
        inbox={@state.inbox}
        pipelines_rev={@state.pipelines_rev}
      />
    </div>
    """
  end
end
