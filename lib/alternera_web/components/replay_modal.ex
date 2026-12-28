defmodule AlterneraWeb.Components.ReplayModal do
  @moduledoc """
  The Replay form: a recorded HTTP exchange, or a request made from scratch,
  edited and sent. It is the body of a Workbench tab (`Workbench.ReplayItem`,
  see "In the Workbench"), which opens it with `opening`, for a stored
  exchange `[open_exchange: exchange_id]`.

  Fixed-size, two-column layout: the editable request on the left, the replay
  response on the right. Body rendering reuses the shared
  `AlterneraDetailsView.body_display` pipeline (masking, prettify controls,
  hex preview) used by the exchange views.

  Masking is respected throughout, mirroring the exchange views' rule
  (a key is masked only when the tenant has masking enabled AND lists the
  key in its configured mask lists — see `DataMasker.config_masked_key?/3`):
  masked header/query-param values render as the mask token in disabled
  inputs — the real value never leaves the server — and the replay sends
  the recorded value. A request body containing
  maskable content is locked read-only (displayed masked) and replayed as
  recorded. For a viewer who may not see masked values those recorded
  values go to the recorded scheme, host and port only; a send that would
  carry them elsewhere is refused (`masked_values_destination/1`).

  "Send" replays the request through the local proxy (via
  `Alternera.Proxy.ReplayExecutor`), so the replay is processed and
  recorded like any other client request.

  Replaying takes the role that may create tests
  (`AlterneraWeb.TestWriteAccess`). A replay sends recorded credentials
  the sender may not see, runs the tenant's pipelines, mocks and spies, and
  can create, change or delete tests with the `ALTERNERA-TEST-*`
  control headers, so it is an action on the tenant, not a read. The pages
  offer **Replay** to that role only; the form reads the role again when it
  opens and on every send (`replay_access/1`), since the event can be pushed
  without the menu item and a role can change while the tab is open.

  When one of the tenant's auth profiles matches the target host, the replay
  can be re-authorized: a token is fetched with the profile's stored
  credentials and replaces the request's `Authorization`.

  A reverse site's exchange goes back in by the reverse listener
  (`ReplayExecutor`'s `:direction`): the proxy option names the site, and
  there is no Record box, since the tenant's recording decides there.

  A page about one pipeline opens the form with `pipeline: %{id:, name:,
  revision:}`, and `draft?: true` while the viewer has an open draft. With
  `through: %{id:, name:, revision:}` in it, the private pipeline whose **Send
  through** opened it, Run starts on Live and the warning says what of that
  one does not run (`through_draft?`: it has changes not saved yet). The
  title row names the pipeline and the request column warns what the send
  will do. After a recorded send through the proxy a second task follows the
  replay's trace (`Pipelines.ReplayRun.find/5`, off this process), marks the
  exchange as a replay of the one opened, and `run_panel/1` says what the
  pipeline did: `:looking`, then `{:ran, _}`, `{:not_run, _}` or `:not_found`.
  A cancel, a new send or a new open drops that task. An open with
  no `pipeline` clears it.

  A pipeline's page opens the form with no stored exchange in two ways:

    * `open_copy: %{pipeline_id:, exchange_id:, direction:}`, the pipeline's
      copy of its connected exchange (`linked_exchange_snapshot`, read through
      `PipelinesLive.PreviewSetup.linked_copy/4`) once the exchange is gone.
      Masking works as on an exchange. The copy holds no direction, so the
      host passes it (`PipelinesLive.ReplayRequest.direction/2`), and no
      client protocol, so it goes as HTTP/1.1. Its values were recorded
      redacted: a header or query param holding `DataRedactor.redacted_value/0`
      starts unchecked with a note, and a send that would carry the token is
      refused, unless re-authorizing supplies that Authorization. A body the
      copy cut (`ExchangeSnapshot.max_body_size/0`), redacted or did not keep
      is said so and refused as it stands; the user edits it, or clears it.
      The replay mark still names the exchange the copy is of.
    * `open_request: %{method:, url:, direction:}`, **New request**
      (`PipelinesLive.ReplayRequest.new/2`): no headers, no body, HTTP/1.1, no
      source and no mark. An example's **Try** (`PipelinesLive.ReplayHost`)
      opens it with `headers`, `body` and `example` (`%{key:, operation:,
      summary:, gaps:}`), which stands above the columns with what the
      request could not be filled in with. A send is refused, logged and shown while the URL
      is not one a request can go to (`ReplayRequest.unfinished_url?/1`).

  ## With the Simulator on

  Behind the tenant's Simulator feature (`TenantFeatures`, asked again on
  every update and event, `gate/1`); off, none of this is drawn or done.

    * An exchange opens on the client's own method, URL and headers
      (`Proxy.OriginalRequest.head_of_exchange/1`), before a pipeline changed
      them. The recorded body is the client's own already.
    * **As recorded** or **Prepared by a pipeline** (`request_mode`): the
      second runs a private pipeline on the request just before it is sent.
      `Components.ReplayPrepared` says who may, and does the preview and the
      send; nothing here holds what a secret was filled in in. With Pipelines
      or the Simulator turned off since, an open form stays on it and sends
      nothing until the user chooses As recorded.
    * While there is no response the right column shows what will be sent
      (`preview`, already masked), made again when the request changes
      (`settle_preview/1`).
    * **Save request** keeps the form as a `Testing.SavedRequest`
      (`Components.ReplaySaved`), and `open_saved: id` opens one again. Its
      saved URL is then the recorded one for the masking rule above, so a
      viewer who may not see masked values saves only what a send would let
      them carry there (`keepable/1`).

  Only HTTP exchanges are replayable (HTTP/1.x and HTTP/2, over http or
  https) — WebSocket upgrades and CONNECT tunnels are excluded at the
  actions-dropdown level.

  **Send** also goes with Cmd+Enter on a Mac and Ctrl+Enter elsewhere, from
  anywhere in the Replay: the `ReplaySend` hook presses the button, so
  a disabled one does nothing and the send takes every refusal a click takes.
  A send that arrives while one is in flight is logged and ignored.

  ## In the Workbench

  `embedded` holds the tab's key. The frame gives the title, the tab and
  Close, and the two columns fill
  the frame's body and scroll inside it (`data-replay-fill`, which gives the
  frame its height in `app.css`). `dom_prefix` goes before
  the ids that are not built from the component's own id, for a second tab of
  a kind in another pane.

  Only the selected tab's component is drawn, so a component that goes away
  must not take the work with it:

    * What the form and the response hold (`@session`) goes to the tab after
      every change, as `{:workbench_item, key, {ReplayModal, :kept, session}}`.
      A component drawn again starts from it (`session`), and takes the
      masking its host read now, so one that lost the permission is masked
      again.
    * The send and the look for its run do not belong to the component
      (`run_off/3`): a task linked to the Workbench's process reports to the
      tab, `{:workbench_item, key, {ReplayModal, :finished, name, ref,
      result}}`, and the tab holds what came until it is drawn (`inbox`). The
      result then goes through `handle_async/3`. `tasks`
      names the task running for each name, so a result nothing waits for any
      more (cancelled, or sent again) is dropped.

  Show on the flow opens the flow tab and this tab stays, for another send.
  """
  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.HttpExchangeComponents
  import AlterneraWeb.NotificationHelpers, only: [notify_error: 2, notify_success: 2]
  import AlterneraWeb.Components.AlterneraDetailsView

  require Logger

  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_badge: 1]
  import AlterneraWeb.AlterneraButton, only: [alternera_button: 1]
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Accounts.TenantRole
  alias Alternera.BinarySlice
  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.Editing.UnsavedPipeline
  alias Alternera.HeaderUtils
  alias Alternera.Intakes.DraftCalls
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Licensing
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinitions.ExampleExpect
  alias Alternera.Pipelines.ExchangeExecutions
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RanPipelines
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.ReplayRun
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.SiteCache
  alias Alternera.Settings
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.AuthTokenCache
  alias Alternera.Testing.Environment
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.Components.PipelineExecutionComponents
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.PipelineNames
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.LastMatch
  alias AlterneraWeb.PipelinesLive.PreviewSetup
  alias AlterneraWeb.PipelinesLive.ReplayRequest
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench.ExampleItem

  # Headers not surfaced for editing: framing headers are recomputed by the
  # transport (Mint sets content-length from the actual body) and proxy-control
  # headers are added by the proxy hop. Host and User-Agent ARE kept (recorded
  # casing/value preserved), and so are ALTERNERA-* headers: the client
  # sent them, and a replay sends them again unless the row is disabled.
  @excluded_headers ~w(content-length transfer-encoding connection proxy-connection proxy-authorization keep-alive upgrade)

  # Recorded headers that make the proxy act rather than identify the
  # request: create, update or delete tests (`AutoMockCreator`), or tie the
  # exchange to a scenario run (`HttpExchangeRecorder`). A replay made to
  # look at a status code must not do that again, so their rows start
  # unchecked. ALTERNERA-TEST-ID only says which mock or spy the request
  # is for, and stays checked.
  @control_headers ~w(alternera-test-create alternera-test-update alternera-test-delete alternera-scenario-execution-id)

  # Header names offered in the name inputs: the proxy's own request-side
  # ALTERNERA-TEST-* headers (read by `TestExecutor`,
  # `AutoMockCreator` and `TestFromExchange`) first, then the common request
  # headers (`HeaderSuggestions`, which leaves out the framing headers in
  # @excluded_headers: the transport sets them).
  @test_header_names ~w(
    alternera-test-id alternera-test-seq alternera-test-labels
    alternera-test-create alternera-test-update alternera-test-delete
    alternera-test-create-include-url alternera-test-create-exclude-url
    alternera-test-create-max-depth alternera-test-spy-url
    alternera-test-mock-url alternera-test-spy-seq
    alternera-test-exclude-path alternera-test-delay
    alternera-test-assert-request-body alternera-test-assert-request-body-skip
  )

  # Bodies larger than this are replayed as-is but not offered for editing.
  @max_editable_body_bytes 1_048_576

  # Cap the response body preview embedded in the modal (the full response is
  # recorded as a new exchange).
  @max_displayed_response_bytes 102_400

  # Ceiling for inflating a compressed request/response body for display
  # (bomb-safe via `Compression.decompress_capped/3`); above it the raw body
  # is shown instead.
  @max_decompressed_body_bytes 10_485_760

  # Methods a replay can repeat without changing anything at the upstream.
  @safe_methods ~w(GET HEAD OPTIONS)

  # What a Workbench tab keeps of the component, which goes when another tab
  # is selected. The masking lists are not here: the host reads them again.
  @session ~w(source exchange_id copy_at request_direction exchange_record load_error
    method client_protocol url url_authority params headers body body_original body_lock
    body_size body_decompressed body_truncated body_problem active_tab mode record_exchange
    replay_summary sending response response_record response_headers response_error
    masking_permitted body_peeked response_headers_stored response_peeked auth_profile_match
    reauthorize reauthorize_touched trace_id run tasks example example_checks sent_request
    environments environment_choice run_choice request_drafts drafts_environment
    drafts_ran draft_elsewhere?
    request_mode prepare_pipeline_id prepare_gone preview preview_for preview_running
    refreshes show_request opened_as saved save_form save_error)a

  # A Workbench tab's component. Drawn for the first time it opens on what
  # the tab asks for, and drawn again it goes on from what the tab kept; a
  # result that came while it was not drawn is taken now.
  @impl true
  def update(assigns, socket) do
    {session, assigns} = Map.pop(assigns, :session)
    {inbox, assigns} = Map.pop(assigns, :inbox, [])
    {opening, assigns} = Map.pop(assigns, :opening, [])

    {socket, assigns} =
      cond do
        Map.has_key?(socket.assigns, :source) -> {socket, assigns}
        session -> {assign(socket, session), assigns}
        true -> {socket, Map.merge(assigns, Map.new(opening))}
      end

    {:ok, socket} = apply_update(assigns, socket)
    {:ok, inbox |> Enum.reduce(socket, &take_finished(&2, &1)) |> keep()}
  end

  defp apply_update(assigns, socket) do
    was_permitted? = socket.assigns[:masking_permitted] == true

    socket =
      socket
      |> assign(Map.drop(assigns, [:open_exchange, :open_copy, :open_request, :open_saved]))
      |> init_defaults()
      |> gate()

    socket =
      case opened(assigns) do
        nil ->
          remask_if_permission_lost(socket, was_permitted?)

        source ->
          socket
          |> assign(source: source, exchange_id: source_exchange_id(source))
          |> ask_may_save()
          |> load_environments()
          |> assign(drafts_ran: [], draft_elsewhere?: false)
          |> assign(request_drafts: [])
          |> load_source(source)
          |> load_request_drafts()
          |> load_recorded_draft()
      end

    {:ok, socket |> load_through() |> settle_preview()}
  end

  # What the tenant's features and the viewer's permissions allow now.
  defp gate(socket) do
    tenant_id = socket.assigns[:tenant_id]
    prepare? = ReplayPrepared.offered?(tenant_id)

    assign(socket,
      simulator?: ReplayPrepared.simulator?(tenant_id),
      prepare?: prepare?,
      # What the host read; a preview and a send ask again.
      prepare_permitted:
        prepare? and
          (socket.assigns.masking_permitted == true or
             not ReplayPrepared.masks_anything?(tenant_id)),
      save?: ReplaySaved.offered?(tenant_id)
    )
    |> ask_may_save()
  end

  # Once, and only once something is opened: it reads the viewer's membership.
  defp ask_may_save(%{assigns: %{source: source, save?: true, may_save: nil}} = socket)
       when source != nil do
    %{assigns: assigns} = socket
    assign(socket, may_save: ReplaySaved.allowed?(assigns[:current_user], assigns[:tenant_id]))
  end

  defp ask_may_save(socket), do: socket

  defp viewer(socket),
    do: %{current_user: socket.assigns[:current_user], tenant_id: socket.assigns[:tenant_id]}

  # What this update opens the form on, if anything.
  defp opened(%{open_exchange: exchange_id}) when not is_nil(exchange_id),
    do: {:exchange, exchange_id}

  defp opened(%{open_copy: %{} = copy}), do: {:copy, copy}
  defp opened(%{open_request: %{} = request}), do: {:request, request}
  defp opened(%{open_saved: id}) when is_binary(id), do: {:saved, id}
  defp opened(_assigns), do: nil

  # The exchange a send repeats: the one the mark names.
  defp source_exchange_id({:exchange, exchange_id}), do: exchange_id
  defp source_exchange_id({:copy, %{exchange_id: exchange_id}}), do: exchange_id
  defp source_exchange_id({:request, _request}), do: nil
  # Known once it is read.
  defp source_exchange_id({:saved, _id}), do: nil

  # The page found that the viewer lost the permission to look at masked
  # values while the modal was open. What they had peeked at sits in
  # editable fields, so the exchange is loaded again, masked; edits made so
  # far are lost with it.
  defp remask_if_permission_lost(socket, was_permitted?) do
    lost? = was_permitted? and socket.assigns.masking_permitted != true
    # A preview may show what a pipeline copied out of a masked value.
    socket = if lost?, do: drop_preview(socket), else: socket

    if lost? and socket.assigns.source != nil and
         anything_peeked?(socket.assigns) do
      %{saved: saved, prepare_pipeline_id: pipeline_id, request_mode: mode} = socket.assigns

      socket = load_source(socket, socket.assigns.source)

      if socket.assigns.load_error,
        do: socket,
        else: assign(socket, saved: saved, prepare_pipeline_id: pipeline_id, request_mode: mode)
    else
      socket
    end
  end

  defp anything_peeked?(assigns) do
    assigns.body_peeked or map_size(assigns.response_peeked) > 0 or
      Enum.any?(assigns.params ++ assigns.headers, &peeked?/1)
  end

  defp peeked?(row), do: Map.get(row, :peeked, false)

  # The pane of the response body keeps the view it is in (Raw or formatted)
  # when the body under it changes: its own hook takes the new body.
  defp swap_response_body(socket, body) do
    push_event(socket, "update_body_display", %{
      "body_id" => response_body_id(socket.assigns),
      "swap_content" => true,
      "content" => body,
      "prettified" => prettified(body)
    })
  end

  defp response_body_id(assigns),
    do: "#{assigns.dom_prefix}body-response-#{assigns.response_record.id}"

  defp prettified(body) do
    with :error <- JsonFormatter.prettify_json(body),
         :error <- AlterneraWeb.XmlFormatter.prettify_xml(body),
         :error <- AlterneraWeb.HtmlFormatter.prettify_html(body) do
      nil
    else
      {:ok, formatted} -> formatted
    end
  end

  defp response_body_scope(assigns) do
    if Map.has_key?(assigns.response_peeked, "resp_body"),
      do: :unmasked,
      else: assigns[:tenant_id]
  end

  # What the response's header list and body pane need to offer peeking: nil
  # for a viewer who may not look at masked values.
  defp response_peek(%{masking_permitted: true} = assigns, target),
    do: %{target: target, values: assigns.response_peeked}

  defp response_peek(_assigns, _target), do: nil

  # What the body of a response or a locked request is masked under: the
  # tenant's masking, or none while the viewer is peeking at the request body.
  defp body_scope(%{body_peeked: true}), do: :unmasked
  defp body_scope(assigns), do: assigns[:tenant_id]

  defp init_defaults(socket) do
    socket
    |> assign_new(:dom_prefix, fn -> "" end)
    |> assign_new(:tasks, fn -> %{} end)
    |> assign_new(:source, fn -> nil end)
    |> assign_new(:exchange_id, fn -> nil end)
    |> assign_new(:copy_at, fn -> nil end)
    |> assign_new(:request_direction, fn -> nil end)
    |> assign_new(:exchange_record, fn -> nil end)
    |> assign_new(:example, fn -> nil end)
    |> assign_new(:load_error, fn -> nil end)
    |> assign_new(:method, fn -> "GET" end)
    |> assign_new(:client_protocol, fn -> "HTTP/1.1" end)
    |> assign_new(:url, fn -> "" end)
    |> assign_new(:url_authority, fn -> nil end)
    |> assign_new(:params, fn -> [] end)
    |> assign_new(:headers, fn -> [] end)
    |> assign_new(:body, fn -> "" end)
    |> assign_new(:body_original, fn -> nil end)
    |> assign_new(:body_lock, fn -> nil end)
    |> assign_new(:body_size, fn -> 0 end)
    |> assign_new(:body_decompressed, fn -> false end)
    |> assign_new(:body_truncated, fn -> false end)
    |> assign_new(:body_problem, fn -> nil end)
    |> assign_can_manage_auth()
    |> assign_new(:active_tab, fn -> "params" end)
    |> assign_new(:mode, fn -> "proxy" end)
    |> assign_new(:record_exchange, fn -> true end)
    |> assign_new(:replay_summary, fn -> nil end)
    |> assign_new(:sending, fn -> false end)
    |> assign_new(:response, fn -> nil end)
    |> assign_new(:example_checks, fn -> [] end)
    |> assign_new(:sent_request, fn -> nil end)
    |> assign_new(:save_example_error, fn -> nil end)
    |> assign_new(:response_record, fn -> nil end)
    |> assign_new(:response_headers, fn -> %{} end)
    |> assign_new(:response_error, fn -> nil end)
    |> assign_new(:masking_enabled, fn -> false end)
    |> assign_new(:masking_permitted, fn -> false end)
    |> assign_new(:body_peeked, fn -> false end)
    |> assign_new(:response_headers_stored, fn -> %{} end)
    |> assign_new(:response_peeked, fn -> %{} end)
    |> assign_new(:mask_headers, fn -> [] end)
    |> assign_new(:mask_query_params, fn -> [] end)
    |> assign_new(:auth_profile_match, fn -> nil end)
    |> assign_new(:reauthorize, fn -> false end)
    |> assign_new(:reauthorize_touched, fn -> false end)
    |> assign_new(:pipeline, fn -> nil end)
    |> assign_new(:draft?, fn -> false end)
    |> assign_new(:through_draft?, fn -> false end)
    |> assign_new(:through_runs, fn -> nil end)
    |> assign_new(:environments, fn -> [] end)
    |> assign_new(:environment_choice, fn -> nil end)
    |> assign_new(:run_choice, fn -> nil end)
    |> assign_new(:request_drafts, fn -> [] end)
    |> assign_new(:drafts_environment, fn -> nil end)
    |> assign_new(:drafts_ran, fn -> [] end)
    |> assign_new(:draft_elsewhere?, fn -> false end)
    |> assign_new(:trace_id, fn -> nil end)
    |> assign_new(:run, fn -> nil end)
    |> assign_new(:request_mode, fn -> :as_recorded end)
    |> assign_new(:prepare_pipeline_id, fn -> nil end)
    |> assign_new(:prepare_gone, fn -> false end)
    |> assign_new(:preview, fn -> nil end)
    |> assign_new(:preview_for, fn -> nil end)
    |> assign_new(:preview_running, fn -> false end)
    |> assign_new(:show_request, fn -> false end)
    |> assign_new(:opened_as, fn -> nil end)
    |> assign_new(:saved, fn -> nil end)
    |> assign_new(:save_form, fn -> nil end)
    |> assign_new(:save_error, fn -> nil end)
    |> assign_new(:may_save, fn -> nil end)
    |> assign_new(:pipelines, fn -> [] end)
    |> assign_new(:pipeline_steps, fn -> [] end)
    |> assign_new(:pipelines_read, fn -> nil end)
    # Counted up by the Workbench's tab when a pipeline is saved, and here by
    # Refresh: the list and the preview are made again.
    |> assign_new(:pipelines_rev, fn -> 0 end)
    |> assign_new(:refreshes, fn -> 0 end)
  end

  defp no_simulator do
    [
      request_mode: :as_recorded,
      prepare_pipeline_id: nil,
      prepare_gone: false,
      show_request: false,
      opened_as: nil,
      saved: nil,
      save_form: nil,
      save_error: nil
    ]
  end

  defp load_source(socket, source) do
    case replay_access(socket) do
      :granted ->
        load_permitted(socket, source)

      access ->
        log_replay_refusal(socket, access)

        socket
        |> forget_exchange()
        |> assign(load_error: replay_refusal_message(access))
    end
  end

  # A refused viewer keeps nothing of an exchange opened earlier: not its
  # rows, not a value peeked at, not the response of its last send.
  defp forget_exchange(socket) do
    socket
    |> drop_run()
    |> drop_preview()
    |> assign(no_simulator())
    |> assign(
      exchange_record: nil,
      example: nil,
      copy_at: nil,
      request_direction: nil,
      url: "",
      url_authority: nil,
      params: [],
      headers: [],
      body: "",
      body_original: nil,
      body_lock: nil,
      body_peeked: false,
      body_problem: nil,
      sending: false,
      response: nil,
      response_record: nil,
      response_headers: %{},
      response_headers_stored: %{},
      response_peeked: %{},
      replay_summary: nil,
      auth_profile_match: nil,
      reauthorize: false
    )
  end

  defp load_permitted(socket, {:exchange, exchange_id}) do
    case Ash.get(HttpExchange, exchange_id,
           actor: socket.assigns[:current_user],
           tenant: socket.assigns[:tenant_id],
           load: [
             :request_headers,
             :query_params,
             :request_text_body,
             :request_binary_body
           ]
         ) do
      {:ok, exchange} ->
        exchange = if socket.assigns.simulator?, do: as_client_sent(exchange), else: exchange
        body = load_request_body(exchange, socket.assigns[:tenant_id])

        fill_form(socket, %{
          record: exchange,
          body: body,
          body_problem: if(elem(body, 0) == nil and announces_body?(exchange), do: :not_recorded),
          body_truncated: exchange.request_is_truncated || false,
          uncheck: & &1
        })

      {:error, error} ->
        Logger.warning("[ReplayModal] Failed to load exchange #{exchange_id}: #{inspect(error)}")
        assign(socket, load_error: "Failed to load the recorded request")
    end
  end

  defp load_permitted(
         socket,
         {:copy, %{pipeline_id: pipeline_id, exchange_id: exchange_id} = open}
       ) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PreviewSetup.linked_copy(pipeline_id, exchange_id, user, tenant_id) do
      {{:ok, copy}, at} ->
        {body, problem} = load_copy_body(copy, tenant_id)

        fill_form(socket, %{
          record: Map.put(copy, :direction, Map.get(open, :direction)),
          copy_at: at,
          body: body,
          body_problem: problem,
          uncheck: &uncheck_redacted/1
        })

      {:gone, nil} ->
        Logger.warning(
          "[ReplayModal] Pipeline #{pipeline_id} keeps no copy of exchange #{exchange_id}"
        )

        socket
        |> forget_exchange()
        |> assign(load_error: "The pipeline no longer holds a copy of this request.")
    end
  end

  defp load_permitted(socket, {:request, request}) do
    body = Map.get(request, :body)

    fill_form(socket, %{
      record: %{
        method: request.method,
        url: request.url,
        request_headers: Map.get(request, :headers, %{})
      },
      direction: request.direction,
      body: {body, nil, byte_size(body || ""), false},
      example: Map.get(request, :example),
      uncheck: & &1
    })
    |> assign(exchange_record: nil)
  end

  defp load_permitted(socket, {:saved, id}) do
    %{current_user: user, tenant_id: tenant_id} = viewer(socket)

    if socket.assigns.simulator? do
      case ReplaySaved.read(id, user, tenant_id) do
        {:ok, saved, content} ->
          fill_saved(socket, saved, content)

        {:error, reason} ->
          Logger.warning("[ReplayModal] Not opened: #{reason}")

          socket
          |> forget_exchange()
          |> assign(load_error: "The saved request could not be read, or is gone.")
      end
    else
      Logger.warning("[ReplayModal] Saved request #{id} not opened: the simulator is off")

      socket
      |> forget_exchange()
      |> assign(load_error: "The simulator is turned off for this tenant.")
    end
  end

  # The request before a pipeline changed it, on the exchange: the URL is
  # then the one its masked values were recorded for.
  defp as_client_sent(exchange) do
    head = OriginalRequest.head_of_exchange(exchange)
    %{exchange | method: head.method, url: head.url, request_headers: head.headers}
  end

  # A saved request, in the shape of the exchange it stands for. Its body was
  # saved decompressed, so a content-encoding compresses it on a send.
  defp fill_saved(socket, saved, content) do
    tenant_id = socket.assigns[:tenant_id]
    headers = for %{name: name, value: value} <- content.headers, do: {name, value}
    body = if content.body != "", do: content.body

    socket =
      socket
      |> fill_form(%{
        record: saved_record(saved, content.url, headers, body, tenant_id),
        header_rows: saved_header_rows(content.headers, socket.assigns),
        body: saved_body(body, headers, tenant_id),
        body_problem: saved_body_problem(body),
        uncheck: & &1
      })
      |> assign(
        exchange_id: saved.source_exchange_id,
        request_mode: saved.mode,
        prepare_pipeline_id: saved.pipeline_id,
        prepare_gone: saved.mode == :prepared and is_nil(saved.pipeline_id),
        saved: %{id: saved.id, name: saved.name},
        mode: to_string(saved.send_mode),
        record_exchange: saved.record_exchange,
        reauthorize_touched: true
      )

    # Only while a profile still matches the host.
    assign(socket,
      reauthorize: saved.reauthorize and socket.assigns.auth_profile_match != nil
    )
  end

  defp saved_body(nil, _headers, _tenant_id), do: {nil, nil, 0, false}

  defp saved_body(body, headers, tenant_id) do
    encoding =
      headers
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    {body, body_lock_reason(body, tenant_id), byte_size(body), encoding != "identity"}
  end

  defp saved_body_problem(body) do
    if is_binary(body) and String.valid?(body) and holds_token?(body), do: :redacted
  end

  defp saved_record(saved, url, headers, body, tenant_id) do
    %{
      id: "saved-#{saved.id}",
      method: saved.method,
      url: url,
      request_headers: headers,
      client_protocol: saved.client_protocol,
      direction: saved.direction,
      environment_id: saved.environment_id,
      client_id: nil,
      reverse_site_id: if(saved.direction == :reverse, do: site_id(url, tenant_id)),
      request_body_size: byte_size(body || ""),
      request_is_truncated: false,
      request_body_decompressed: true,
      request_content_type: HeaderUtils.get_header_case_insensitive(headers, "content-type")
    }
    |> Map.merge(stored_body(body))
  end

  # As an exchange stores one, for a locked body's pane.
  defp stored_body(body) do
    if String.valid?(body || ""),
      do: %{
        request_storage_type: :inline_text,
        request_text_body: body,
        request_binary_body: nil
      },
      else: %{
        request_storage_type: :inline_binary,
        request_text_body: nil,
        request_binary_body: body
      }
  end

  defp site_id(url, tenant_id) do
    case SiteCache.match(URI.parse(url).host || "") do
      {:ok, %{site_id: id, tenant_id: ^tenant_id}} -> id
      _no_site_of_the_tenant -> nil
    end
  end

  # The form on what was opened: `form.record` is an exchange or what stands
  # for one, and `form.uncheck` takes the rows off a copy's redacted values.
  defp fill_form(socket, form) do
    %{record: record, body: {body, body_lock, body_size, body_decompressed}} = form
    url = record.url || ""
    uncheck = form.uncheck

    # Rows hold the real (recorded) param values; the URL shown masks any
    # masked param so the recorded secret never lands in the URL field.
    params = url |> derive_params(socket.assigns, []) |> uncheck.()
    display_url = rebuild_url(url, params)
    problem = Map.get(form, :body_problem)

    socket
    |> drop_run()
    |> drop_preview()
    |> assign(no_simulator())
    |> assign(
      load_error: nil,
      exchange_record: record,
      example: Map.get(form, :example),
      copy_at: Map.get(form, :copy_at),
      request_direction: Map.get(form, :direction),
      method: record.method || "GET",
      client_protocol: Map.get(record, :client_protocol) || "HTTP/1.1",
      url: display_url,
      url_authority: url_authority(display_url),
      params: params,
      headers:
        uncheck.(
          Map.get(form, :header_rows) ||
            build_header_rows(record.request_headers, socket.assigns)
        ),
      body: if(body_lock == nil, do: body || "", else: ""),
      body_original: body,
      body_lock: body_lock,
      body_peeked: false,
      body_size: body_size,
      body_decompressed: body_decompressed,
      body_truncated: Map.get(form, :body_truncated, false),
      body_problem: problem,
      active_tab: if(problem, do: "body", else: "params"),
      mode: "proxy",
      record_exchange: true,
      environment_choice: nil,
      run_choice: nil,
      replay_summary: nil,
      sending: false,
      response: nil,
      response_record: nil,
      response_headers: %{},
      response_headers_stored: %{},
      response_peeked: %{},
      response_error: nil,
      # Reset so compute_auth_match sees a fresh no-match state and applies
      # the default-on rule below on every open, not just the first.
      auth_profile_match: nil,
      reauthorize: false,
      reauthorize_touched: false
    )
    |> compute_auth_match(display_url)
  end

  # A row of a copy that holds the redaction token starts unchecked.
  defp uncheck_redacted(rows) do
    Enum.map(rows, fn row ->
      if redacted?(row), do: %{row | enabled: false}, else: row
    end)
  end

  defp redacted?(row), do: holds_token?(effective_value(row))

  defp holds_token?(text), do: String.contains?(text, DataRedactor.redacted_value())

  # A copy's request body, as `load_request_body/2` gives it, and what stops
  # it going out as it stands: `:cut`, `:redacted`, `:not_kept`, `:not_recorded` or nil. The
  # copy holds text or nothing, so nothing here reads a file.
  defp load_copy_body(%{request_text_body: text} = copy, tenant_id)
       when is_binary(text) and text != "" do
    {body, decompressed?} = inflate_request_body(text, copy)

    problem =
      cond do
        copy.request_is_truncated == true -> :cut
        holds_token?(body) -> :redacted
        true -> nil
      end

    {{body, body_lock_reason(body, tenant_id), byte_size(body), decompressed?}, problem}
  end

  defp load_copy_body(%{request_storage_type: storage}, _tenant_id)
       when storage in ["not_copied", "capture_failed"],
       do: {{nil, nil, 0, false}, :not_kept}

  defp load_copy_body(_copy, _tenant_id), do: {{nil, nil, 0, false}, nil}

  # The problem still standing: an edit that no longer is the recorded body
  # and holds no token ends it, as does Clear body. A locked body has no edit.
  defp body_unsendable(%{body_problem: nil}), do: nil
  defp body_unsendable(%{body_problem: problem, body_lock: lock}) when lock != nil, do: problem

  defp body_unsendable(%{body_problem: problem, body: body, body_original: original}) do
    if body == (original || "") or holds_token?(body), do: problem
  end

  defp body_problem_title(:cut), do: "The stored copy cut this body"
  defp body_problem_title(:redacted), do: "This body holds redacted values"
  defp body_problem_title(:not_recorded), do: "This body was not recorded"
  defp body_problem_title(:not_kept), do: "The stored copy does not hold this body"

  defp body_problem_text(:cut) do
    "It keeps the first #{div(ExchangeSnapshot.max_body_size(), 1024)} KB, so the body " <>
      "cannot go as it was recorded."
  end

  defp body_problem_text(:redacted),
    do: "The token would go out as it stands; replace it with a real value."

  defp body_problem_text(:not_recorded),
    do: "The request had a body, and the recording does not hold it."

  defp body_problem_text(:not_kept),
    do: "The request had a body the copy has no text of."

  # Whether the recorded head says that a body followed. A call refused at the
  # door (a bad `Alternera-Draft` header), one recorded by its head alone and a
  # failed capture have none stored, and would otherwise go out empty.
  defp announces_body?(exchange) do
    headers = exchange.request_headers || %{}
    length = HeaderUtils.get_header_case_insensitive(headers, "content-length")

    case Integer.parse(to_string(length)) do
      {length, _rest} -> length > 0
      :error -> HeaderUtils.get_header_case_insensitive(headers, "transfer-encoding") != nil
    end
  end

  # Returns {body_binary_or_nil, lock_reason_or_nil, size, decompressed?}
  defp load_request_body(exchange, tenant_id) do
    storage_info = %{
      storage_type: exchange.request_storage_type,
      content: exchange.request_text_body || exchange.request_binary_body,
      file_path: exchange.request_body_file_path
    }

    case BodyStorage.retrieve_body(storage_info) do
      {:ok, body} when is_binary(body) and body != "" ->
        {body, decompressed?} = inflate_request_body(body, exchange)
        {body, body_lock_reason(body, tenant_id), byte_size(body), decompressed?}

      _ ->
        {nil, nil, 0, false}
    end
  end

  # Hands the editor the body in the DEcompressed domain. The recorder stores
  # request bodies inflated when tenant decompression is enabled
  # (`request_body_decompressed: true`); otherwise the stored bytes are the raw
  # wire payload, inflated here when the recorded request carries a supported
  # `content-encoding`. Returns `{body, decompressed?}` — when `decompressed?`
  # is true the body is recompressed to match the outgoing header on send
  # (`outgoing_wire_body/3`). On inflate failure the raw bytes are kept and
  # sent as recorded.
  defp inflate_request_body(body, %{request_body_decompressed: true}), do: {body, true}

  defp inflate_request_body(body, exchange) do
    encoding =
      exchange.request_headers
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    case encoding do
      "identity" ->
        {body, false}

      _ ->
        case Compression.decompress_capped(body, encoding, @max_decompressed_body_bytes) do
          {:ok, inflated} ->
            {inflated, true}

          {:error, reason} ->
            Logger.warning(
              "[ReplayModal] Failed to decompress #{encoding} recorded request body " <>
                "(#{byte_size(body)} B): #{inspect(reason)}; replaying the recorded bytes"
            )

            {body, false}
        end
    end
  end

  # nil = freely editable; otherwise the reason the body is read-only.
  # A body whose masked rendering differs from the raw body contains masked
  # content — it must not be viewable or editable, so it's locked and the
  # replay sends the recorded bytes.
  defp body_lock_reason(body, tenant_id) do
    cond do
      not String.valid?(body) -> :binary
      byte_size(body) > @max_editable_body_bytes -> :too_large
      DataMasker.mask_body(body, tenant_id) != body -> :masked
      true -> nil
    end
  end

  defp body_lock_message(:masked),
    do: "Body contains masked content — read-only; the replay sends the recorded body."

  defp body_lock_message(:binary), do: "Binary body — replayed as recorded."
  defp body_lock_message(:too_large), do: "Body too large to edit — replayed as recorded."

  # Recorded headers are stored as JSONB, so the original wire order is already
  # lost; we surface them in the stored map's enumeration order (best-effort)
  # rather than re-sorting, and preserve name casing and duplicate values.
  defp build_header_rows(headers, assigns) when is_map(headers) do
    Enum.flat_map(headers, fn {name, value} ->
      name = to_string(name)

      if replayable_header?(name) do
        enabled? = not HeaderUtils.lower_in?(name, @control_headers)
        for value <- List.wrap(value), do: header_row(name, to_string(value), enabled?, assigns)
      else
        []
      end
    end)
  end

  defp build_header_rows(_, _), do: []

  # In the order and with the checkboxes it was saved with.
  defp saved_header_rows(headers, assigns) do
    for %{name: name, value: value, enabled: enabled?} <- headers,
        replayable_header?(name),
        do: header_row(name, value, enabled?, assigns)
  end

  defp header_row(name, value, enabled?, assigns) do
    %{
      key: name,
      value: value,
      enabled: enabled?,
      masked: masked_key?(name, assigns.masking_enabled, assigns.mask_headers),
      # Masked values are read-only by default (the recorded value rides
      # home server-side, never to the browser). `override: true` swaps in
      # `override_value` — lets the user paste a fresh secret (e.g. a live
      # session cookie) without ever exposing the recorded one.
      override: false,
      override_value: ""
    }
  end

  defp replayable_header?(name), do: String.downcase(name) not in @excluded_headers

  # Masking follows the TENANT'S configured mask list only (shared rule in
  # DataMasker.config_masked_key?/3) — the always-on built-in sensitive-key
  # patterns are intentionally NOT applied here: replay needs to send/edit
  # values like Cookie/Authorization, and a tenant that configures no masking
  # should see them in the clear.
  defp masked_key?(key, masking_enabled, mask_list),
    do: DataMasker.config_masked_key?(key, masking_enabled, mask_list)

  defp mask_token, do: DataMasker.mask_value()

  defp header_name_suggestions do
    HeaderSuggestions.merge([
      Enum.map(@test_header_names, &%{value: &1, description: "Read by the proxy's tests"}),
      HeaderSuggestions.catalogue(:request)
    ])
  end

  # The Authorization tab lives on the tenant settings page, whose mount admits
  # licensed super admins and (non-disabled) tenant admins only — mirror that
  # gate so the modal never renders a "Manage" link the target page would
  # bounce. Computed once per modal instance (assign_new).
  #
  # A page that already knows the answer passes it as `tenant_admin` (its
  # `:can_create_pipeline`, which is the same licensed-super-admin-or-tenant-
  # admin check, made at mount from the mount's memberships), and the modal
  # does not read the membership again.
  defp assign_can_manage_auth(socket) do
    assign_new(socket, :can_manage_auth_profiles, fn ->
      manage_auth_profiles_allowed?(
        socket.assigns[:current_user],
        socket.assigns[:tenant_id],
        socket.assigns[:tenant_admin]
      )
    end)
  end

  defp manage_auth_profiles_allowed?(nil, _tenant_id, _tenant_admin), do: false
  defp manage_auth_profiles_allowed?(_user, nil, _tenant_admin), do: false

  defp manage_auth_profiles_allowed?(_user, _tenant_id, tenant_admin)
       when is_boolean(tenant_admin),
       do: tenant_admin

  defp manage_auth_profiles_allowed?(user, tenant_id, _tenant_admin) do
    (user.is_super_admin and Alternera.Licensing.feature_enabled?(:super_admin_bypass)) or
      TenantRole.tenant_admin?(user, tenant_id)
  end

  # Recomputes the host-bound auth-profile match (025 FR-008/FR-009/FR-023)
  # against the current URL's host and stores it in `:auth_profile_match`.
  # Re-authorize defaults ON when a profile newly matches (no-match → match,
  # including modal open) for a user who may re-authorize, and stays off for
  # everyone else — unless the user has explicitly touched the toggle
  # this modal session, in which case their choice is preserved across any
  # sequence of URL edits (including no-match round-trips). When the URL no
  # longer matches an enabled profile, `:reauthorize` is reset to false —
  # there's nothing left to re-authorize against.
  defp compute_auth_match(socket, url) do
    newly_matched? = socket.assigns[:auth_profile_match] == nil
    touched? = socket.assigns[:reauthorize_touched] || false

    case match_auth_profile(socket.assigns[:tenant_id], url) do
      {:ok, profile} when newly_matched? and not touched? ->
        assign(socket, auth_profile_match: profile, reauthorize: true)

      {:ok, profile} ->
        assign(socket, auth_profile_match: profile)

      :nomatch ->
        assign(socket, auth_profile_match: nil, reauthorize: false)
    end
  end

  defp match_auth_profile(nil, _url), do: :nomatch

  defp match_auth_profile(tenant_id, url),
    do: AuthHostMatcher.match_url(tenant_id, url)

  # Re-resolves the matched profile at SEND time rather than reusing the
  # struct captured when the modal opened: a profile edit or credential
  # rotation between open and send must be honored, and a token fetched with
  # rotated-away credentials would otherwise be re-cached under the shared
  # {tenant, profile, nil} key that probes also use.
  defp fresh_auth_profile(false, _had_match?, _tenant_id, _url), do: {:ok, nil}
  defp fresh_auth_profile(_reauthorize, false, _tenant_id, _url), do: {:ok, nil}

  defp fresh_auth_profile(true, true, tenant_id, url) do
    case match_auth_profile(tenant_id, url) do
      {:ok, profile} ->
        {:ok, profile}

      :nomatch ->
        Logger.warning(
          "[ReplayModal] Matched auth profile disappeared between open and send " <>
            "for host #{inspect(AuthHostMatcher.host_of(url))}"
        )

        {:error,
         "The authorization profile for this host was changed or disabled — " <>
           "review the request and send again"}
    end
  end

  defp grant_type_label(:oauth2_client_credentials), do: "OAuth2 Client Credentials"
  defp grant_type_label(:oauth2_password), do: "OAuth2 Password"
  defp grant_type_label(:oauth2_refresh_token), do: "OAuth2 Refresh Token"
  defp grant_type_label(:static_token), do: "Static Token"
  defp grant_type_label(other), do: to_string(other)

  @doc """
  Resolves the header tuples to actually send for a replay, given the
  re-authorize toggle and the current host-bound auth-profile match (025
  FR-020/FR-021/FR-024).

  When `reauthorize?` is false, or there is no matching enabled profile, the
  base tuples are returned byte-identically — zero behavior change from the
  pre-025 replay path (FR-021). When true and a profile matches, a token is
  fetched (`AuthTokenCache.ensure_token/4`) for the environment the replay
  runs in (`opts` `:environment_id`, nil for none; `opts` `:trace_id` is
  the trace the fetch is recorded in, the replay's) and written into the Authorization header
  (`AuthTokenCache.authorize/5`, preserving any existing header's
  casing). A token-fetch failure surfaces its detail as an error — the replay
  is not sent (FR-024).
  """
  @spec resolve_outgoing_headers(
          boolean(),
          AuthProfile.t() | nil,
          String.t() | nil,
          [{String.t(), String.t()}],
          keyword()
        ) :: {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def resolve_outgoing_headers(reauthorize, profile, tenant_id, headers, opts \\ [])

  def resolve_outgoing_headers(false, _profile, _tenant_id, headers, _opts), do: {:ok, headers}
  def resolve_outgoing_headers(_reauthorize, nil, _tenant_id, headers, _opts), do: {:ok, headers}

  def resolve_outgoing_headers(true, %AuthProfile{} = profile, tenant_id, headers, opts) do
    {environment_id, opts} = Keyword.pop(opts, :environment_id)
    AuthTokenCache.authorize(headers, tenant_id, profile, environment_id, opts)
  end

  @impl true
  def handle_event(event, params, socket) do
    {:noreply, socket} = on_event(event, params, gate(socket))
    {:noreply, socket |> settle_preview() |> keep()}
  end

  # Save as example: the request as sent and its response, inflated as it
  # is shown, open a new example's tab filled in from them.
  defp on_event("save_as_example", _params, socket) do
    case {socket.assigns.sent_request, socket.assigns.response} do
      {%{} = sent, %{} = response} ->
        {body, _inflated?} = maybe_decompress(response.body || "", response.headers)

        request =
          Map.put(sent, :response, %{
            status: response.status,
            headers: response.headers,
            body: body
          })

        case ExampleItem.open_from(
               socket,
               socket.assigns.tenant_id,
               socket.assigns.current_user,
               request
             ) do
          :ok ->
            {:noreply, assign(socket, :save_example_error, nil)}

          {:error, reason} ->
            Logger.warning("[ReplayModal] Save as example refused: #{reason}")
            {:noreply, assign(socket, :save_example_error, reason)}
        end

      _nothing_sent ->
        Logger.warning("[ReplayModal] Ignoring Save as example with no response")
        {:noreply, socket}
    end
  end

  # Show on the flow: the host goes to the run. Only a run found; the event
  # can be pushed without the button.
  defp on_event("show_run", _params, socket) do
    case {socket.assigns.run, socket.assigns.pipeline} do
      {{:ran, %{exchange_id: exchange_id}}, %{id: pipeline_id}} ->
        {:noreply,
         show_run(socket, %{
           pipeline_id: pipeline_id,
           exchange_id: exchange_id,
           # What ran, not what Run was moved to since.
           request_draft: (socket.assigns[:replay_summary] || %{})[:request_draft]
         })}

      {run, _pipeline} ->
        Logger.warning("[ReplayModal] Ignoring Show on the flow with no run (#{inspect(run)})")
        {:noreply, socket}
    end
  end

  defp on_event("set_tab", %{"tab" => tab}, socket)
       when tab in ["params", "headers", "body"] do
    {:noreply, assign(socket, active_tab: tab)}
  end

  # The control is not drawn, or drawn disabled, for who may not: this is for
  # what reaches the server regardless.
  defp on_event("set_request_mode", %{"mode" => "as_recorded"}, socket),
    do: {:noreply, change_mode(socket, :as_recorded)}

  defp on_event("set_request_mode", %{"mode" => "prepared"}, socket) do
    %{current_user: user, tenant_id: tenant_id} = viewer(socket)

    cond do
      not socket.assigns.prepare? ->
        Logger.warning("[ReplayModal] Ignoring Prepared by a pipeline: off in #{tenant_id}")
        {:noreply, notify_error(socket, ReplayPrepared.turned_off(tenant_id))}

      not ReplayPrepared.may_prepare?(user, tenant_id) ->
        {:noreply, socket |> prepare_refused() |> notify_error(ReplayPrepared.not_permitted())}

      true ->
        {:noreply, change_mode(socket, :prepared)}
    end
  end

  defp on_event("refresh_preview", _params, socket),
    do: {:noreply, refresh_preview(socket)}

  # Back from a response, or an error, to what will be sent.
  defp on_event("show_request", _params, %{assigns: %{simulator?: true}} = socket),
    do: {:noreply, socket |> assign(:show_request, true) |> refresh_preview()}

  defp on_event("show_response", _params, socket),
    do: {:noreply, assign(socket, :show_request, false)}

  # Save request, or Rename on a saved one.
  defp on_event("open_save_request", _params, socket) do
    if may_save?(socket) do
      name = if saved = socket.assigns.saved, do: saved.name, else: ""
      {:noreply, assign(socket, save_form: save_form(name), save_error: nil)}
    else
      {:noreply, save_refused(socket)}
    end
  end

  defp on_event("close_save_request", _params, socket),
    do: {:noreply, assign(socket, save_form: nil, save_error: nil)}

  defp on_event("save_request", %{"saved_request" => %{"name" => name}}, socket)
       when is_binary(name) do
    socket =
      if socket.assigns.simulator?, do: assign(socket, :save_form, save_form(name)), else: socket

    {:noreply, save_request(socket, name)}
  end

  # Save changes: under the name it has.
  defp on_event("save_changes", _params, %{assigns: %{saved: %{name: name}}} = socket),
    do: {:noreply, save_request(socket, name)}

  defp on_event(event, _params, socket)
       when event in ["show_request", "save_changes", "save_request"] do
    Logger.warning("[ReplayModal] Ignoring #{event}: nothing it is for")
    {:noreply, socket}
  end

  defp on_event("form_changed", form_params, socket) do
    target = form_params["_target"] || []

    socket =
      socket
      |> assign(method: form_params["method"] || socket.assigns.method)
      |> assign(body: Map.get(form_params, "body", socket.assigns.body))
      |> assign(headers: parse_rows(form_params["headers"], socket.assigns.headers))
      |> assign(mode: form_params["mode"] || socket.assigns.mode)
      # An unchecked checkbox is absent from form params.
      # (None is drawn for a reverse exchange: the tenant's recording decides.)
      |> assign(
        record_exchange:
          if(record_box?(socket.assigns),
            do: form_params["record_exchange"] == "true",
            else: socket.assigns.record_exchange
          )
      )
      |> assign(reauthorize: form_params["reauthorize"] == "true")
      |> assign_environment(target, form_params)
      |> assign_pipeline(target, form_params)

    # An explicit flip of the re-authorize toggle is remembered for the rest
    # of this modal session so compute_auth_match never overrides it.
    socket =
      if target == ["reauthorize"] do
        assign(socket, reauthorize_touched: true)
      else
        socket
      end

    {:noreply,
     socket |> apply_form_target(target, form_params) |> follow_site() |> load_through()}
  end

  defp on_event("add_param", _params, socket) do
    {:noreply, assign(socket, params: socket.assigns.params ++ [empty_row()])}
  end

  defp on_event("add_header", _params, socket) do
    {:noreply, assign(socket, headers: socket.assigns.headers ++ [empty_row()])}
  end

  defp on_event("remove_param", %{"index" => index}, socket) do
    params = List.delete_at(socket.assigns.params, String.to_integer(index))
    {:noreply, assign(socket, params: params, url: rebuild_url(socket.assigns.url, params))}
  end

  defp on_event("remove_header", %{"index" => index}, socket) do
    {:noreply,
     assign(socket, headers: List.delete_at(socket.assigns.headers, String.to_integer(index)))}
  end

  # Flip a masked header between read-only (send recorded value) and override
  # (type a fresh value). Resets the typed value each flip so the recorded
  # secret is never pre-filled into the editable input.
  defp on_event("toggle_override", %{"index" => index}, socket) do
    headers =
      List.update_at(socket.assigns.headers, String.to_integer(index), fn row ->
        if Map.get(row, :masked, false) do
          %{row | override: not Map.get(row, :override, false), override_value: ""}
        else
          row
        end
      end)

    {:noreply, assign(socket, headers: headers)}
  end

  # The peek button beside a masked header or query param, and beside the
  # lock of a body with masked content. The modal holds the recorded values
  # server-side, so a peek reads nothing: it checks the viewer's permission
  # again and turns the row (or the body) into an ordinary editable one.
  # Hiding masks it again, with what it holds then.
  defp on_event("reveal_masked_value", %{"row" => ref}, socket) do
    user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    if MaskingAccess.unmasked?(user, tenant_id) do
      {:noreply, set_peeked(socket, ref, true)}
    else
      Logger.warning(
        "[ReplayModal] Refused a peek: user #{inspect(user && Map.get(user, :id))} may not " <>
          "see unmasked data in tenant #{inspect(tenant_id)}"
      )

      {:noreply,
       socket
       |> assign(:masking_permitted, false)
       |> remask_if_permission_lost(true)
       |> notify_error("You are not allowed to see masked values")}
    end
  end

  defp on_event("hide_masked_value", %{"row" => ref}, socket) do
    {:noreply, set_peeked(socket, ref, false)}
  end

  # A body the copy cannot send as recorded: the request goes without one.
  defp on_event("clear_copy_body", _params, socket) do
    {:noreply,
     assign(socket,
       body: "",
       body_original: nil,
       body_lock: nil,
       body_peeked: false,
       body_size: 0,
       body_decompressed: false,
       body_problem: nil
     )}
  end

  # The shortcut and the button stop at a disabled Send; this is for what
  # reaches the server regardless, which would start a second request.
  defp on_event("send_replay", _params, %{assigns: %{sending: true}} = socket) do
    Logger.warning("[ReplayModal] Ignoring a send while one is in flight")
    {:noreply, socket}
  end

  defp on_event("send_replay", _params, socket) do
    case replay_access(socket) do
      :granted -> {:noreply, send_replay(socket)}
      access -> {:noreply, refuse_replay(socket, access)}
    end
  end

  defp on_event("cancel_replay", _params, socket) do
    # Cancelling the async task kills its process, which closes the Mint
    # connection it owns — aborting the in-flight upstream request. No
    # handle_async fires for a cancelled task.
    {:noreply,
     socket
     |> cancel_off(:send_replay)
     |> drop_run()
     |> assign(
       sending: false,
       response: nil,
       response_error: "Replay cancelled",
       replay_summary: nil
     )}
  end

  # Body-display control events (Prettify / Raw / Expand nested), targeted at
  # this component by the shared `body_display` markup. The http_tab versions
  # reload the record from the DB; here the response is in-memory, so the
  # content comes from the synthesized records in assigns.
  # Fetches the raw body instead of the modal carrying a second copy of it
  # (see the same handler in HttpTab for the measurements).
  defp on_event("show_raw_body", params, socket) do
    body_id = body_id_param(params)

    payload =
      case displayable_content(body_id, socket) do
        {:ok, :text, content} ->
          %{"body_id" => body_id, "is_prettified" => false, "content" => content}

        _ ->
          %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  defp on_event("collapse_nested_json", params, socket) do
    body_id = body_id_param(params)

    {:noreply,
     push_event(socket, "update_body_display", %{"body_id" => body_id, "is_collapsed" => true})}
  end

  defp on_event("prettify_body", params, socket) do
    body_id = body_id_param(params)

    payload =
      case displayable_content(body_id, socket) do
        {:ok, :text, text} ->
          %{"body_id" => body_id, "is_prettified" => true, "has_nested" => json_has_nested?(text)}

        _ ->
          %{"body_id" => body_id, "is_prettified" => true}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  defp on_event("expand_nested_json", params, socket) do
    body_id = body_id_param(params)

    socket =
      with {:ok, :text, text} <- displayable_content(body_id, socket),
           {:ok, expanded} <- JsonFormatter.prettify_json_with_nested(text, true) do
        push_event(socket, "update_body_display", %{
          "body_id" => body_id,
          "content" => expanded,
          "is_expanded" => true,
          "is_prettified" => true
        })
      else
        _ -> socket
      end

    {:noreply, socket}
  end

  # A prepared send says what it sent, as it may be shown; the rest is as
  # any send's.
  @impl true
  def handle_async(:send_replay, {:ok, {:prepared, shown, result}}, socket),
    do: handle_async(:send_replay, {:ok, result}, assign(socket, :sent_request, shown))

  def handle_async(:preview, {:ok, {:ok, preview}}, socket),
    do: {:noreply, assign(socket, preview: preview, preview_running: false)}

  def handle_async(:preview, {:ok, :not_permitted}, socket) do
    preview = ReplayPrepared.refused(ReplayPrepared.not_permitted())
    asked_for = socket.assigns.preview_for

    {:noreply,
     socket
     |> prepare_refused()
     |> assign(preview: preview, preview_for: asked_for, preview_running: false)}
  end

  # What it exited with can hold the request, and stays out of the log.
  def handle_async(:preview, {:exit, _reason}, socket) do
    Logger.error("[ReplayModal] The task of a preview crashed")

    {:noreply,
     assign(socket,
       preview: ReplayPrepared.refused("The preview failed unexpectedly."),
       preview_running: false
     )}
  end

  def handle_async(:send_replay, {:ok, {:ok, response}}, socket) do
    {:noreply,
     socket
     |> assign(
       sending: false,
       response: response,
       example_checks: example_checks(socket.assigns.example, response),
       response_record: build_response_record(response),
       response_headers: response_headers_for_display(response.headers, socket.assigns),
       response_headers_stored: fold_response_headers(response.headers),
       response_peeked: %{},
       response_error: nil
     )
     |> find_run()}
  end

  def handle_async(:send_replay, {:ok, {:error, message}}, socket) do
    Logger.warning("[ReplayModal] Replay request failed: #{inspect(message)}")
    {:noreply, assign(socket, sending: false, response: nil, response_error: message)}
  end

  def handle_async(:send_replay, {:exit, reason}, socket) do
    Logger.warning("[ReplayModal] Replay task crashed: #{inspect(reason)}")

    {:noreply,
     assign(socket, sending: false, response: nil, response_error: "Replay failed unexpectedly")}
  end

  # What a send belongs to is its trace: a result for any other is stale.
  def handle_async(:find_run, {:ok, {trace_id, found}}, socket) do
    if trace_id == socket.assigns.trace_id,
      do: {:noreply, assign(socket, :run, found)},
      else: {:noreply, socket}
  end

  def handle_async(:find_run, {:exit, reason}, socket) do
    Logger.error("[ReplayModal] Looking for the replay's run crashed: #{inspect(reason)}")
    {:noreply, assign(socket, :run, :not_found)}
  end

  defp apply_form_target(socket, ["url" | _], form_params) do
    # URL is the source of truth: re-derive the query-param rows, keeping
    # the previous rows so masked params' real values survive (the URL
    # shows them as the mask token). The auth-profile match is
    # recomputed against the new host (FR-023), and the Host header
    # follows the new host (`follow_host/3`).
    url = form_params["url"] || ""

    {headers, authority} =
      follow_host(socket.assigns.headers, socket.assigns.url_authority, url)

    socket
    |> assign(
      url: url,
      url_authority: authority,
      headers: headers,
      params: derive_params(url, socket.assigns, socket.assigns.params)
    )
    |> compute_auth_match(url)
  end

  defp apply_form_target(socket, ["params" | _], form_params) do
    # Param rows changed: rebuild the URL's query string.
    params = parse_rows(form_params["params"], socket.assigns.params)
    assign(socket, params: params, url: rebuild_url(socket.assigns.url, params))
  end

  defp apply_form_target(socket, _target, form_params) do
    socket
    |> assign(url: form_params["url"] || socket.assigns.url)
    |> assign(params: parse_rows(form_params["params"], socket.assigns.params))
  end

  # After a send: what a pipeline's page asked for, and only a replay that
  # the proxy recorded leaves a run to find.
  defp find_run(socket) do
    case socket.assigns do
      %{
        pipeline: %{id: pipeline_id},
        trace_id: trace_id,
        replay_summary: %{mode: "proxy", recorded: true}
      }
      when is_binary(trace_id) ->
        user = socket.assigns[:current_user]
        tenant_id = socket.assigns[:tenant_id]
        source_id = socket.assigns.exchange_id

        socket
        |> assign(:run, :looking)
        |> run_off(:find_run, fn ->
          found = ReplayRun.find(trace_id, pipeline_id, user, tenant_id)
          mark_replay(found, source_id, tenant_id)
          {trace_id, found}
        end)

      _no_run_to_find ->
        socket
    end
  end

  # A new request repeats nothing.
  defp mark_replay(_found, nil, _tenant_id), do: :ok

  defp mark_replay({state, %{exchange_id: exchange_id}}, source_id, tenant_id)
       when state in [:ran, :not_run],
       do: ReplayRun.mark(exchange_id, source_id, tenant_id)

  defp mark_replay(:not_found, _source_id, _tenant_id), do: :ok

  defp drop_run(socket) do
    socket
    |> cancel_off(:find_run)
    |> assign(trace_id: nil, run: nil)
  end

  # Shows the run on the flow, in a tab of its own; this one stays, to send
  # again.
  defp show_run(socket, run) do
    flow =
      FlowComponents.workbench_key(run.pipeline_id, run.exchange_id,
        tab: :executions,
        request_draft: run.request_draft
      )

    send(self(), {:workbench_open, flow, socket.assigns.tenant_id})
    socket
  end

  # Work off this process. The component can go before the work is done, and
  # an async task reports to the component that started it: the result would
  # be lost. So the task reports to the tab (see "In the Workbench").
  defp run_off(socket, name, fun) do
    task = start_task(socket.assigns.embedded, name, fun)
    update(socket, :tasks, &Map.put(&1, name, task))
  end

  # Linked, so it ends with the Workbench; what it raises is its result.
  defp start_task(key, name, fun) do
    workbench = self()
    ref = make_ref()

    {:ok, pid} =
      Task.start_link(fn ->
        result =
          try do
            {:ok, fun.()}
          catch
            kind, reason -> {:exit, {kind, reason, __STACKTRACE__}}
          end

        send(workbench, {:workbench_item, key, {__MODULE__, :finished, name, ref, result}})
      end)

    {ref, pid}
  end

  # Killing the task closes the Mint connection it owns, as `cancel_async/2`
  # does. Unlinked first: the Workbench does not trap exits.
  defp cancel_off(socket, name) do
    case socket.assigns.tasks do
      %{^name => {_ref, pid}} = tasks ->
        Process.unlink(pid)
        Process.exit(pid, :kill)
        assign(socket, :tasks, Map.delete(tasks, name))

      _nothing_running ->
        socket
    end
  end

  @doc "Whether `session` still waits for this result of a task (`take_finished/2`)."
  @spec awaited?(map(), {atom(), reference(), term()}) :: boolean()
  def awaited?(%{tasks: tasks}, {name, ref, _result}), do: match?(%{^name => {^ref, _pid}}, tasks)

  defp take_finished(socket, {name, _ref, result} = finished) do
    if awaited?(socket.assigns, finished) do
      socket = update(socket, :tasks, &Map.delete(&1, name))
      {:noreply, socket} = handle_async(name, result, socket)
      socket
    else
      Logger.debug("[ReplayModal] Dropping a #{name} result nothing waits for")
      socket
    end
  end

  # The tab keeps what changed.
  defp keep(%{assigns: %{embedded: key}} = socket) do
    session = Map.take(socket.assigns, @session)

    if session == socket.assigns[:kept] do
      socket
    else
      send(self(), {:workbench_item, key, {__MODULE__, :kept, session}})
      assign(socket, :kept, session)
    end
  end

  # Read on open and on every send, never from an assign: the send event can
  # be pushed without the menu item, and a role can change while the modal
  # is open.
  defp replay_access(socket) do
    TestWriteAccess.check(socket.assigns[:current_user], socket.assigns[:tenant_id])
  end

  defp log_replay_refusal(socket, access) do
    TestWriteAccess.log_refusal(
      "ReplayModal replay",
      socket.assigns[:current_user],
      socket.assigns[:tenant_id],
      access
    )
  end

  # Nothing is sent. A denied user loses the form with it; an answer that
  # could not be read changes nothing, and the same send can be tried again.
  defp refuse_replay(socket, access) do
    log_replay_refusal(socket, access)

    case access do
      :denied ->
        socket
        |> forget_exchange()
        |> assign(load_error: replay_refusal_message(access), response_error: nil)

      :unknown ->
        assign(socket,
          sending: false,
          response: nil,
          response_record: nil,
          replay_summary: nil,
          response_error: replay_refusal_message(access)
        )
    end
  end

  defp replay_refusal_message(:denied),
    do: TestWriteAccess.refusal_message(:denied, "replay a request")

  defp replay_refusal_message(:unknown),
    do: TestWriteAccess.refusal_message(:unknown, "replay a request")

  # The tenant's environments that run here, for the Environment select;
  # without the licence the built-in Saved one alone. A remote
  # one serves its requests on its own installation, so a send here
  # cannot run in it: it is not offered, and `assign_environment/3`
  # refuses it.
  defp load_environments(socket) do
    tenant_id = socket.assigns[:tenant_id]

    environments =
      if is_binary(tenant_id) do
        licensed? = Licensing.feature_enabled?(:environments)

        case Environment.by_tenant(tenant_id,
               actor: socket.assigns[:current_user],
               tenant: tenant_id
             ) do
          {:ok, environments} ->
            for environment <- environments,
                environment.location != :remote,
                licensed? or environment.builtin,
                do: Map.take(environment, [:id, :name, :source, :builtin])

          {:error, error} ->
            Logger.error(
              "Failed to read the environments of tenant #{tenant_id} for a replay: " <>
                inspect(error)
            )

            []
        end
      else
        []
      end

    assign(socket, environments: environments)
  end

  # The open requests whose drafts a send through the pipeline runs, for Run:
  # its own, or those of the pipelines it calls (`Intakes.DraftCalls`).
  defp load_request_drafts(%{assigns: %{pipeline: %{}} = assigns} = socket) do
    case draft_offers(assigns) do
      {:ok, offers} ->
        assign(socket,
          request_drafts: offers ++ not_reached(offers, assigns),
          drafts_environment: offers_environment(assigns)
        )

      # Logged where it was read.
      {:error, _reason} ->
        assign(socket, request_drafts: [])
    end
  end

  defp load_request_drafts(socket), do: assign(socket, request_drafts: [])

  # The request picked under Run whose drafts the site's environment does not
  # reach: it stays listed, saying so, or Run would show another choice than
  # the one a send takes.
  defp not_reached(offers, assigns) do
    with id when is_binary(id) <- picked_draft(assigns),
         false <- Enum.any?(offers, &(&1.id == id)),
         %{} = known <- offer(assigns, id) || offered_live(id, assigns) do
      [Map.merge(known, %{own?: false, called: [], around: [], reached?: false})]
    else
      _listed_or_none -> []
    end
  end

  defp picked_draft(%{run_choice: {:draft, id}}), do: id
  defp picked_draft(%{run_choice: nil, pipeline: %{run_draft: id}}), do: id
  defp picked_draft(_assigns), do: nil

  defp offered_live(id, assigns) do
    case draft_offers(assigns, nil) do
      {:ok, offers} -> Enum.find(offers, &(&1.id == id))
      # Logged where it was read.
      {:error, _reason} -> nil
    end
  end

  # A new request's URL names the reverse site, whose environment decides
  # which drafts a send reaches.
  defp follow_site(%{assigns: %{pipeline: %{}} = assigns} = socket) do
    if offers_environment(assigns) == assigns.drafts_environment,
      do: socket,
      else: load_request_drafts(socket)
  end

  defp follow_site(socket), do: socket

  # Which revision of the private pipeline it was opened from the chosen Run
  # reaches (`chosen`), and which Last saved version does (`saved`, nil where
  # Run does not list that). Read again when Run changes, and when a
  # pipeline was saved or released.
  defp load_through(%{assigns: %{pipeline: %{through: %{id: id}} = pipeline} = assigns} = socket) do
    environment = serving_environment(assigns)
    read_for = {pipeline, environment, assigns.pipelines_rev}

    if match?(%{for: ^read_for}, assigns.through_runs) do
      socket
    else
      run = &DraftCalls.revision_run(pipeline.id, id, &1, assigns[:tenant_id])
      saved = Enum.find(assigns.environments, & &1.builtin)

      assign(socket,
        through_runs: %{for: read_for, chosen: run.(environment), saved: saved && run.(saved.id)}
      )
    end
  end

  defp load_through(socket), do: assign(socket, through_runs: nil)

  defp draft_offers(assigns), do: draft_offers(assigns, offers_environment(assigns))

  defp draft_offers(assigns, environment_id) do
    DraftCalls.offers(
      assigns.pipeline.id,
      environment_id,
      assigns[:current_user],
      assigns[:tenant_id]
    )
  end

  defp offers_environment(assigns), do: draft_environment(assigns) || url_environment(assigns)

  # What a draft's send runs for the pipelines without one: the site's
  # environment's, else Live.
  defp draft_environment(assigns), do: if(reverse?(assigns), do: site_environment(assigns))

  # With no pipeline (the monitor), Run is asked about an exchange that ran a
  # request's draft alone: that request, while it is open and holds one.
  # It is offered only while the request holds every draft that ran: with one
  # made live or discarded, that pipeline would run live unsaid. On a pipeline's
  # page, whose own drafts are listed already, this tells a draft that is gone
  # from one of another pipeline.
  defp load_recorded_draft(%{assigns: assigns} = socket) do
    with %{ran: "draft", request_id: id} when is_binary(id) <- draft_fact(assigns),
         false <- Enum.any?(assigns.request_drafts, &(&1.id == id)),
         {:ok, ran} <- drafts_ran(assigns),
         {:ok, [%{request: request} | _] = held} <- open_drafts(id, assigns),
         [] <- missing(ran, held) do
      if assigns.pipeline,
        do: assign(socket, draft_elsewhere?: true),
        else: assign(socket, request_drafts: [Map.take(request, [:id, :title])], drafts_ran: ran)
    else
      _none_or_logged -> socket
    end
  end

  # The pipelines whose draft ran on the exchange. None for an exchange whose
  # executions are not stored (any more): then only the request is asked.
  defp drafts_ran(%{exchange_id: id} = assigns),
    do: ExchangeExecutions.drafted(id, assigns[:current_user], assigns[:tenant_id])

  defp missing(ran, held) do
    held = MapSet.new(held, & &1.pipeline.id)
    Enum.reject(ran, &MapSet.member?(held, &1.pipeline_id))
  end

  # The drafts an open request holds, as the viewer reads them.
  defp open_drafts(request_id, assigns) do
    request = %Intake{id: request_id, tenant_id: assigns[:tenant_id]}

    with {:ok, [%{draft: draft} | _] = entries} <-
           Drafts.for_request(request, assigns[:current_user]),
         true <- Drafts.open?(draft) do
      {:ok, entries}
    else
      {:error, _logged} = error -> error
      _closed_or_none -> {:ok, []}
    end
  end

  # What the exchange being repeated ran instead of Live, or why its draft
  # header was refused.
  defp draft_fact(%{exchange_record: %{} = exchange}),
    do: ExchangeMetadata.get(Map.get(exchange, :metadata), :draft)

  defp draft_fact(_assigns), do: nil

  # Only one of the tenant's environments, as the select lists them: the
  # id travels on the replay's internal token, which the door takes as
  # given (`RequestEnvironment.put/2`).
  defp assign_environment(socket, ["environment"], form_params) do
    case form_params["environment"] do
      id when id in [nil, ""] ->
        assign(socket, environment_choice: {:chosen, nil})

      id ->
        if Enum.any?(socket.assigns.environments, &(&1.id == id)) do
          assign(socket, environment_choice: {:chosen, id})
        else
          Logger.warning(
            "[ReplayModal] Ignoring environment #{inspect(id)}: not one of tenant " <>
              "#{socket.assigns[:tenant_id]}'s"
          )

          socket
        end
    end
  end

  # What runs, of what Run lists: the value comes from the browser.
  defp assign_environment(socket, ["run"], %{"run" => run}) do
    case Enum.find(run_options(socket.assigns), &(run_value(&1.choice) == run)) do
      %{choice: choice} ->
        assign(socket, run_choice: choice)

      nil ->
        Logger.warning(
          "[ReplayModal] Ignoring run choice #{inspect(run)}: not offered in tenant " <>
            "#{socket.assigns[:tenant_id]}"
        )

        socket
    end
  end

  defp assign_environment(socket, _target, _form_params), do: socket

  # Only a private pipeline the picker offers, switched on.
  defp assign_pipeline(socket, ["prepare_pipeline"], %{"prepare_pipeline" => id}) do
    if Enum.any?(socket.assigns.pipelines, &(&1.id == id and &1.enabled)) do
      assign(socket, prepare_pipeline_id: id, prepare_gone: false)
    else
      if id != "",
        do: Logger.warning("[ReplayModal] Ignoring pipeline #{inspect(id)}: not one to pick")

      assign(socket, prepare_pipeline_id: nil)
    end
  end

  defp assign_pipeline(socket, _target, _form_params), do: socket

  # The environment a send through the forward door runs in: the one
  # picked, else the one the exchange ran in. Through the reverse door the
  # site decides, and without environments there is nothing to pick.
  defp chosen_environment(%{environments: []}), do: nil

  defp chosen_environment(assigns) do
    if assigns.mode == "proxy" and not reverse?(assigns) do
      case assigns.environment_choice do
        {:chosen, id} -> id
        # Live picked over what the exchange ran, which may be an environment.
        nil -> if choice(assigns) != :live, do: recorded_environment(assigns)
      end
    end
  end

  defp recorded_environment(%{exchange_record: %{} = exchange, environments: environments}) do
    id = Map.get(exchange, :environment_id)
    if Enum.any?(environments, &(&1.id == id)), do: id
  end

  defp recorded_environment(_assigns), do: nil

  # On a pipeline's page Run lists the environments.
  defp environment_picker?(assigns) do
    assigns.pipeline == nil and assigns.environments != [] and assigns.mode == "proxy" and
      not reverse?(assigns)
  end

  # The environment the send runs in: on a pipeline's page the one Run names,
  # else through the forward door the one chosen; through the reverse door
  # what the site resolves to (or the client its key signs in as,
  # `RequestEnvironment.resolve/2`), read from the exchange being replayed. A
  # direct send runs no pipelines.
  defp run_environment(%{mode: "proxy"} = assigns) do
    case choice(assigns) do
      {:environment, id} -> id
      live when assigns.pipeline == nil and live in [nil, :live] -> outside_environment(assigns)
      _same when assigns.pipeline == nil -> repeated_environment(assigns)
      _draft_or_live -> draft_environment(assigns)
    end
  end

  defp run_environment(_assigns), do: nil

  defp outside_environment(assigns),
    do: if(reverse?(assigns), do: site_environment(assigns), else: chosen_environment(assigns))

  # What the exchange ran, sent again in the app: in its environment, which gives
  # it its variables, secrets and settings, unless another is picked.
  defp repeated_environment(assigns) do
    if reverse?(assigns),
      do: recorded_environment(assigns) || site_environment(assigns),
      else: chosen_environment(assigns)
  end

  defp site_environment(%{exchange_record: %{} = exchange}) do
    RequestEnvironment.resolve(
      Map.get(exchange, :client_id),
      Map.get(exchange, :reverse_site_id)
    )
  end

  defp site_environment(_assigns), do: nil

  # Where the request runs, which a new request to a reverse site leaves to
  # the site of its URL. The texts speak of it, and a pipeline prepares the
  # request in it.
  defp serving_environment(assigns), do: run_environment(assigns) || url_environment(assigns)

  defp url_environment(%{exchange_record: nil, mode: "proxy"} = assigns) do
    with true <- reverse?(assigns),
         id when id != nil <- site_id(outgoing_url(assigns), assigns[:tenant_id]) do
      RequestEnvironment.resolve(nil, id)
    else
      _no_site -> nil
    end
  end

  defp url_environment(_assigns), do: nil

  defp runs_what(assigns) do
    case choice(assigns) do
      {:draft, id} ->
        offer = offer(assigns, id)

        text =
          runs_drafts(offer, assigns) ||
            "Runs the draft of #{request_title(assigns, id)} as last saved, with " <>
              "#{around(assigns)} around it. The live pipeline does not change."

        text <> drafts_around(offer, assigns)

      :saved ->
        "Runs the last saved version of every pipeline, released or not."

      :unsaved ->
        "Runs the pipeline with the changes not saved yet, as they are when you send, with " <>
          "the live pipelines around it. Nothing is saved, and the live pipeline does not change."

      _live_or_environment ->
        runs_revision(assigns)
    end
  end

  # The drafts the pipeline reaches through its calls, and what runs of the
  # pipeline itself. Nil when its own draft is all there is, or from the monitor.
  defp runs_drafts(%{called: [_ | _] = called} = offer, %{pipeline: %{name: name}} = assigns) do
    [own | names] = PipelineNames.short([name | Enum.map(called, & &1.name)])

    if offer.own?,
      do:
        "Runs the drafts of #{sentence([own | names])} as last saved, with " <>
          "#{around(assigns)} around them. The live pipelines do not change.",
      else:
        "Runs #{served_as(own, assigns)} with the #{if match?([_], names), do: "draft", else: "drafts"} " <>
          "of #{sentence(names)} as last saved. The live pipelines do not change."
  end

  defp runs_drafts(%{reached?: false}, _assigns),
    do:
      "What this site runs calls none of the pipelines this request drafts, so nothing is " <>
        "sent. Pick another under Run."

  defp runs_drafts(_own_alone_or_none, _assigns), do: nil

  # The request's drafts of pipelines that may wrap this one.
  defp drafts_around(%{around: [_ | _] = around}, %{pipeline: %{name: name}}) do
    case Enum.map(around, &PipelineNames.beside(&1.name, name)) do
      [one] -> " The draft of #{one} runs too if the request goes through it."
      names -> " The drafts of #{sentence(names)} run too if the request goes through them."
    end
  end

  defp drafts_around(_offer, _assigns), do: ""

  defp served_as(name, assigns) do
    case served_word(assigns) do
      "Live" -> "the live #{name}"
      "Last saved" -> "the last saved #{name}"
      "Live in " <> environment -> "#{name} as #{environment} serves it"
    end
  end

  # What a pipeline that has no draft runs as, in a word.
  defp served_word(assigns) do
    case Enum.find(assigns.environments, &(&1.id == serving_environment(assigns))) do
      nil -> "Live"
      %{builtin: true} -> "Last saved"
      %{source: :saves} -> "Last saved"
      %{name: name} -> "Live in #{name}"
    end
  end

  defp offer(assigns, id), do: Enum.find(assigns.request_drafts, &(&1.id == id))

  defp own_draft?(assigns, id) do
    case offer(assigns, id) do
      %{own?: own?} -> own?
      _not_known -> true
    end
  end

  defp sentence(names) do
    case Enum.split(names, -1) do
      {[], [one]} -> one
      {rest, [last]} -> Enum.join(rest, ", ") <> " and " <> last
    end
  end

  # A token's call lays the drafts over what is saved, and so does its replay
  # from the monitor (`DraftCall.again/1`).
  defp around(assigns) do
    if assigns.pipeline == nil and DraftCall.again(draft_fact(assigns)) != nil,
      do: "the other pipelines as last saved",
      else: "the live pipelines"
  end

  defp through(%{pipeline: %{through: %{} = through}}), do: through
  defp through(_assigns), do: nil

  # What of the private pipeline it was opened from this send does not run:
  # its unsaved changes, or what is saved but not released. A request's drafts
  # are named by their own text. Unsaved changes of the main flow may call
  # others than what is live, so only the first is said of them.
  defp not_run(assigns) do
    with %{name: name, revision: revision} <- through(assigns),
         false <- match?({:draft, _id}, choice(assigns)),
         %{chosen: chosen, saved: saved} <- assigns.through_runs do
      [name | _main] = PipelineNames.short([name, assigns.pipeline.name])

      Enum.reject(
        [
          if(not unsaved?(assigns), do: saved_not_run(name, revision, chosen, saved)),
          unsaved_not_run(name, assigns)
        ],
        &is_nil/1
      )
    else
      _nothing_to_say -> []
    end
  end

  defp saved_not_run(_name, revision, {:ok, revision}, _saved), do: nil
  defp saved_not_run(_name, _revision, :unknown, _saved), do: nil

  defp saved_not_run(name, revision, chosen, saved) do
    {what, them} =
      if chosen == :none,
        do: {"That does not run #{name}", "it"},
        else: {"Saved changes to #{name} are not released and do not run", "them"}

    if saved == {:ok, revision},
      do: "#{what}: pick Last saved version to run #{them}.",
      else: what <> "."
  end

  defp unsaved_not_run(name, %{through_draft?: true}),
    do: "The unsaved changes to #{name} do not run."

  defp unsaved_not_run(_name, _assigns), do: nil

  defp runs_revision(%{pipeline: %{revision: revision}} = assigns) do
    case Enum.find(assigns.environments, &(&1.id == serving_environment(assigns))) do
      %{builtin: true} ->
        "Runs the last saved version of every pipeline, released or not."

      %{source: :saves, name: name} ->
        "Runs saved revision #{revision}, as #{name} follows saves."

      %{name: name}
      when is_map_key(assigns.pipeline, :through) and assigns.pipeline.through != nil ->
        "Runs what #{name} serves."

      %{name: name} ->
        "Runs what #{name} serves, which may not be saved revision #{revision}."

      nil ->
        cond do
          through(assigns) != nil ->
            "Runs what is live."

          Releases.control?(assigns[:tenant_id]) ->
            "Runs what is live, which may not be saved revision #{revision}."

          true ->
            "Runs saved revision #{revision}."
        end
    end
  end

  defp send_replay(%{assigns: %{request_mode: :prepared}} = socket) do
    %{current_user: user, tenant_id: tenant_id} = viewer(socket)

    cond do
      not socket.assigns.prepare? ->
        refuse_send(socket, ReplayPrepared.turned_off(tenant_id))

      not ReplayPrepared.may_prepare?(user, tenant_id) ->
        socket |> prepare_refused() |> refuse_send(ReplayPrepared.not_permitted())

      socket.assigns.prepare_pipeline_id == nil ->
        refuse_send(socket, "Choose a pipeline first.")

      true ->
        # What is still redacted is judged on what the pipeline made of it.
        case draft_to_run(socket.assigns) do
          {:ok, draft} -> send_to_permitted(socket, draft)
          {:refused, message} -> refuse_draft(socket, message)
        end
    end
  end

  defp send_replay(%{assigns: %{source: {:saved, _id}, simulator?: false}} = socket),
    do: refuse_send(socket, "The simulator is turned off for this tenant.")

  defp send_replay(socket) do
    with {:ok, draft} <- draft_to_run(socket.assigns),
         nil <- unsendable(socket.assigns) do
      send_to_permitted(socket, draft)
    else
      {:refused, message} -> refuse_draft(socket, message)
      message -> refuse_send(socket, message)
    end
  end

  # The draft the send runs, as `ReplayExecutor` takes it, read again on every
  # send, as the viewer. One that cannot run is refused: the send never goes
  # through the live pipeline in its place.
  defp draft_to_run(assigns) do
    case choice(assigns) do
      {:draft, request_id} -> request_draft_to_run(request_id, assigns)
      :unsaved -> unsaved_to_run(assigns)
      :saved -> {:ok, %{draft_call: DraftCall.again(draft_fact(assigns))}}
      _live_or_environment -> {:ok, %{}}
    end
  end

  # All of the request's drafts run, as they did on the exchange, and every one
  # that ran must still be there to.
  defp request_draft_to_run(request_id, %{pipeline: nil} = assigns) do
    ran = assigns.drafts_ran

    with {:ok, [_ | _] = held} <- open_drafts(request_id, assigns),
         [] <- missing(ran, held),
         nil <- Enum.find_value(held, &draft_refusal(&1, ran)) do
      case DraftCall.again(draft_fact(assigns)) do
        nil -> {:ok, %{request_draft: request_id}}
        draft_call -> {:ok, %{draft_call: draft_call}}
      end
    else
      message when is_binary(message) -> {:refused, message}
      _none_or_logged -> {:refused, "The draft is no longer there, so nothing was sent."}
    end
  end

  # The pipeline's own draft, and those it calls or that may wrap it: exactly
  # what the text under Run names, else the send is refused and the text says
  # what runs now (`refuse_draft/2`).
  defp request_draft_to_run(request_id, assigns) do
    shown = offer(assigns, request_id) || %{own?: true, called: [], around: []}

    with {:ok, offers} <- draft_offers(assigns),
         :ok <- own_to_run(request_id, shown.own?, assigns),
         offer when offer != nil <- Enum.find(offers, &(&1.id == request_id)),
         true <- runs(offer) == runs(shown) do
      {:ok, %{request_draft: request_id}}
    else
      {:refused, _message} = refused ->
        refused

      nil when is_map_key(shown, :reached?) ->
        {:refused, "What this site runs reaches none of the request's drafts."}

      nil ->
        {:refused, "The draft is no longer there."}

      false ->
        {:refused, "The request's drafts changed. Look at what runs now, then send again."}

      # Logged where it was read.
      {:error, _reason} ->
        {:refused, "The draft could not be read."}
    end
  end

  defp runs(offer), do: {offer.own?, ids(offer.called), ids(offer.around)}
  defp ids(drafted), do: drafted |> Enum.map(& &1.id) |> Enum.sort()

  # The request's entry under Run as it is now. One that is gone keeps its
  # entry, or the next send would run the live pipeline in its place.
  defp refuse_draft(socket, message) do
    with {:draft, id} <- choice(socket.assigns),
         %{} <- socket.assigns.pipeline,
         {:ok, offers} <- draft_offers(socket.assigns),
         %{} = now <- Enum.find(offers, &(&1.id == id)) do
      drafts = Enum.map(socket.assigns.request_drafts, &if(&1.id == id, do: now, else: &1))
      assign(socket, request_drafts: drafts)
    else
      _unchanged -> socket
    end
    |> refuse_send(message)
  end

  defp own_to_run(_request_id, false, _assigns), do: :ok

  defp own_to_run(request_id, true, assigns) do
    case Drafts.fetch(
           request_id,
           assigns.pipeline.id,
           assigns[:current_user],
           assigns[:tenant_id]
         ) do
      {:ok, %{draft: draft}} ->
        cond do
          not Drafts.open?(draft) ->
            {:refused, "The request is closed, so its draft no longer runs."}

          message = unreachable(draft, false) ->
            {:refused, message}

          true ->
            :ok
        end

      # Logged by `fetch/4`, or no such draft any more.
      {:error, _reason} ->
        {:refused, "The draft is no longer there."}
    end
  end

  # Why a held draft that ran on the exchange would not run now, nil when it
  # would. A pipeline that a Call step ran may be private.
  defp draft_refusal(%{draft: draft, pipeline: pipeline}, ran) do
    case Enum.filter(ran, &(&1.pipeline_id == pipeline.id)) do
      [] -> nil
      runs -> unreachable(draft, Enum.all?(runs, & &1.called?))
    end
  end

  defp unreachable(draft, called?) do
    definition = RequestDraft.attrs(draft.definition)

    cond do
      definition[:private] == true and not called? ->
        "The draft makes the pipeline private, so no request reaches it."

      definition[:enabled] == false ->
        "The draft switches the pipeline off, so no request runs it."

      true ->
        nil
    end
  end

  defp unsaved_to_run(assigns) do
    user = assigns[:current_user]

    with {:ok, stored} <-
           Ash.get(Pipeline, assigns.pipeline.id, actor: user, tenant: assigns[:tenant_id]),
         {:ok, pipeline} <- UnsavedPipeline.read(stored, user) do
      {:ok, %{open_draft: pipeline}}
    else
      {:error, reason} -> {:refused, unsaved_refusal(reason, assigns)}
    end
  end

  defp unsaved_refusal(:none, _assigns),
    do: "There are no unsaved changes any more: pick Live pipeline under Run."

  defp unsaved_refusal(:disabled, _assigns),
    do: "The unsaved changes switch the pipeline off, so no request runs it."

  defp unsaved_refusal(:private, _assigns),
    do: "The unsaved changes make the pipeline private, so no request reaches it."

  defp unsaved_refusal({:invalid, messages}, _assigns),
    do: "The unsaved changes have errors, so nothing was sent: " <> Enum.join(messages, "; ")

  defp unsaved_refusal(reason, assigns) do
    Logger.error(
      "[ReplayModal] Unsaved changes of pipeline #{assigns.pipeline.id} not read: " <>
        inspect(reason)
    )

    "The unsaved changes could not be read."
  end

  # A send that would carry what is no real value, or go nowhere real.
  defp unsendable(assigns) do
    case assigns.source do
      {:request, _request} ->
        unfinished_url(assigns)

      {:copy, _copy} ->
        redacted_row(assigns) || copy_body_refusal(assigns)

      {:saved, _id} ->
        unfinished_url(assigns) || redacted_row(assigns) || copy_body_refusal(assigns)

      _exchange ->
        copy_body_refusal(assigns)
    end
  end

  defp unfinished_url(assigns) do
    if ReplayRequest.unfinished_url?(outgoing_url(assigns)) do
      "Fill in the URL first: it needs an http or https host, and no placeholder " <>
        "such as <host> or {id} left in it."
    end
  end

  defp redacted_row(assigns) do
    rows = for row <- assigns.headers ++ assigns.params, sends_token?(row, assigns), do: row.key

    if rows != [] do
      "Recorded redacted in the stored copy, so not sent: #{Enum.join(rows, ", ")}. " <>
        "Type a value or uncheck the row."
    end
  end

  defp sends_token?(row, assigns) do
    row.enabled and String.trim(row.key) != "" and redacted?(row) and
      not reauthorized?(row, assigns)
  end

  # Re-authorizing replaces this row's value before the send.
  defp reauthorized?(row, assigns) do
    assigns.reauthorize and assigns.auth_profile_match != nil and row in assigns.headers and
      String.downcase(String.trim(row.key)) == "authorization"
  end

  defp copy_body_refusal(assigns) do
    case body_unsendable(assigns) do
      nil -> nil
      :redacted -> "The body still holds redacted values: replace them, or clear the body."
      :cut -> "The stored copy cut this body: edit it, or clear it."
      :not_recorded -> "This request's body was not recorded: write one, or clear it."
      :not_kept -> "The stored copy does not hold this body: write one, or clear it."
    end
  end

  defp refuse_send(socket, message) do
    Logger.warning(
      "[ReplayModal] Refused a send on #{inspect(elem(socket.assigns.source, 0))}: #{message}"
    )

    assign(socket,
      sending: false,
      response: nil,
      response_record: nil,
      replay_summary: nil,
      response_error: message
    )
  end

  defp send_to_permitted(socket, draft) do
    case masked_values_destination(socket.assigns) do
      :ok ->
        start_replay(socket, draft)

      {:refused, recorded_origin} ->
        Logger.warning(
          "[ReplayModal] Refused a replay of exchange #{socket.assigns.exchange_id}: user " <>
            "#{inspect(socket.assigns[:current_user] && socket.assigns.current_user.id)} may " <>
            "not see masked values and the request would carry them away from #{recorded_origin}"
        )

        assign(socket,
          sending: false,
          response: nil,
          response_record: nil,
          replay_summary: nil,
          response_error:
            "Masked values are only replayed to where they were recorded for, " <>
              "#{recorded_origin}. Uncheck or override them to send this request " <>
              "elsewhere; a body with masked content cannot be sent elsewhere."
        )
    end
  end

  defp start_replay(socket, draft) do
    mode = mode_atom(socket.assigns.mode)
    tenant_id = socket.assigns[:tenant_id]
    reauthorize = socket.assigns.reauthorize
    had_match? = socket.assigns.auth_profile_match != nil
    body_decompressed = socket.assigns.body_decompressed
    # The replay and its token fetch share one trace (`Proxy.TraceContext`),
    # by which `find_run/1` knows it afterwards.
    trace_id = Uniq.UUID.uuid7()

    request = %{
      method: socket.assigns.method,
      url: outgoing_url(socket.assigns),
      headers: enabled_header_tuples(socket.assigns.headers),
      body: outgoing_body(socket.assigns),
      client_protocol: socket.assigns.client_protocol,
      mode: mode,
      tenant_id: tenant_id,
      direction: exchange_direction(socket.assigns),
      record_exchange: recorded?(socket.assigns),
      in_app: in_app?(socket.assigns)
    }

    environment = sent_environment(socket.assigns)

    # Read here: the task's closure must not capture the socket, which would
    # copy all of it to the task's process.
    environment_id = run_environment(socket.assigns)

    prepare =
      if socket.assigns.request_mode == :prepared do
        profile = socket.assigns.auth_profile_match

        socket.assigns
        |> prepare_ask()
        |> Map.merge(%{
          attrs:
            request
            |> Map.merge(draft)
            |> Map.put(:trace_id, trace_id)
            |> put_environment(environment),
          mode: mode,
          trace_id: trace_id,
          profile: if(reauthorize && profile, do: Map.take(profile, [:id, :name])),
          body_decompressed: body_decompressed,
          body_problem: prepared_body_problem(socket.assigns),
          new_url?: elem(socket.assigns.source, 0) in [:request, :saved]
        })
      end

    socket =
      socket
      |> drop_run()
      |> assign(
        trace_id: trace_id,
        sending: true,
        # What Save as example takes (`ExampleItem.open_from/4`).
        # A prepared one is known when it was sent.
        sent_request: if(!prepare, do: Map.take(request, [:method, :url, :headers, :body])),
        save_example_error: nil,
        show_request: false,
        response: nil,
        response_record: nil,
        response_headers: %{},
        response_headers_stored: %{},
        response_peeked: %{},
        response_error: nil,
        # Snapshot the routing/record choice now, so the response note can't
        # drift if the user changes the selector while the result is shown.
        replay_summary: %{
          mode: socket.assigns.mode,
          recorded: will_record?(socket.assigns),
          reverse: reverse?(socket.assigns),
          request_draft: request_draft_id(socket.assigns),
          ran: ran_label(socket.assigns),
          # What each pipeline of the list of what ran is marked with.
          served: served_word(socket.assigns),
          drafted: if(unsaved?(socket.assigns), do: "Unsaved changes", else: "Draft")
        }
      )
      |> run_off(
        :send_replay,
        send_task(prepare, fn ->
          # Token fetch (when re-authorizing) happens here, off the LiveView
          # process, so the UI stays responsive. When not re-authorizing (or no
          # profile matches), this is byte-identical to the pre-025 send (FR-021).
          with {:ok, profile} <-
                 fresh_auth_profile(reauthorize, had_match?, tenant_id, request.url),
               {:ok, headers} <-
                 resolve_outgoing_headers(reauthorize, profile, tenant_id, request.headers,
                   trace_id: trace_id,
                   environment_id: environment_id
                 ),
               {:ok, body} <- outgoing_wire_body(request.body, headers, body_decompressed) do
            ReplayExecutor.replay(
              request
              |> Map.merge(draft)
              |> Map.put(:headers, headers)
              |> Map.put(:body, body)
              |> Map.put(:trace_id, trace_id)
              |> put_environment(environment)
            )
          end
        end)
      )

    socket
  end

  # A redacted value is looked for in what the pipeline made of the body. A
  # body the recording lacks is no problem once one was typed in.
  defp prepared_body_problem(%{body_problem: :redacted}), do: :redacted
  defp prepared_body_problem(assigns), do: body_unsendable(assigns)

  defp send_task(nil, as_recorded), do: as_recorded
  defp send_task(asked, _as_recorded), do: fn -> ReplayPrepared.send_prepared(asked) end

  # What a preview and a prepared send both ask (`ReplayPrepared`).
  defp prepare_ask(assigns) do
    %{
      request: form_request(assigns),
      pipeline_id: assigns.prepare_pipeline_id,
      tenant_id: assigns[:tenant_id],
      user: assigns[:current_user],
      environment_id: serving_environment(assigns)
    }
  end

  defp form_request(assigns) do
    %{
      method: assigns.method,
      url: outgoing_url(assigns),
      headers: enabled_header_tuples(assigns.headers),
      body: outgoing_body(assigns)
    }
  end

  # -- what will be sent -----------------------------------------------------

  defp change_mode(socket, mode) do
    if socket.assigns.request_mode == mode,
      do: socket,
      else: socket |> drop_preview() |> assign(request_mode: mode, response_error: nil)
  end

  # Found not to be allowed any more: masked again, as a refused peek is.
  defp prepare_refused(socket) do
    %{current_user: user, tenant_id: tenant_id} = viewer(socket)

    Logger.warning(
      "[ReplayModal] Refused Prepared by a pipeline: user #{inspect(user && user.id)} may not " <>
        "see unmasked data in tenant #{inspect(tenant_id)}"
    )

    socket
    |> assign(masking_permitted: false, prepare_permitted: false)
    |> remask_if_permission_lost(true)
  end

  defp drop_preview(socket) do
    socket
    |> cancel_off(:preview)
    |> assign(preview: nil, preview_for: nil, preview_running: false)
  end

  # The preview shown stays until the next one comes.
  defp refresh_preview(socket) do
    socket
    |> assign(:preview_for, nil)
    |> update(:refreshes, &(&1 + 1))
  end

  # After every event and update: the preview is made again when what it
  # shows was changed. As recorded it is made here, prepared in a task.
  defp settle_preview(%{assigns: %{simulator?: true, source: source, load_error: nil}} = socket)
       when source != nil do
    socket = read_pipelines(socket)
    request = form_request(socket.assigns)
    asked_for = preview_key(request, socket.assigns)

    # What the form opened on, to say whether it was edited.
    socket =
      if socket.assigns.opened_as,
        do: socket,
        else: assign(socket, :opened_as, :erlang.phash2(request))

    if socket.assigns.preview_for == asked_for,
      do: socket,
      else: socket |> assign(:preview_for, asked_for) |> make_preview(request)
  end

  # Off, or nothing loaded: nothing of it is kept, but that an open
  # request was to be prepared. `send_replay/1` refuses that one; as recorded
  # it would go out unprepared with no word.
  defp settle_preview(%{assigns: assigns} = socket) do
    mode =
      if assigns[:source] != nil && assigns[:load_error] == nil &&
           assigns[:request_mode] == :prepared,
         do: :prepared,
         else: :as_recorded

    if assigns[:preview] == nil and assigns[:preview_for] == nil and assigns[:save_form] == nil and
         (assigns[:request_mode] || :as_recorded) == mode,
       do: socket,
       else: socket |> drop_preview() |> assign(request_mode: mode, save_form: nil)
  end

  defp preview_key(request, assigns) do
    prepared =
      if assigns.request_mode == :prepared do
        {assigns.prepare?, assigns.prepare_pipeline_id, serving_environment(assigns),
         assigns.pipelines_rev, assigns.refreshes}
      end

    :erlang.phash2({
      request,
      redacted_rows(assigns),
      assigns.masking_enabled,
      assigns.mask_headers,
      assigns.mask_query_params,
      prepared
    })
  end

  # Pipelines turned off: none runs, and the send is refused the same way.
  defp make_preview(
         %{assigns: %{request_mode: :prepared, prepare?: false} = assigns} = socket,
         request
       ) do
    fields = ReplayPrepared.redacted_fields(redacted_rows(assigns), request.body)

    socket
    |> cancel_off(:preview)
    |> assign(
      preview: ReplayPrepared.refused(ReplayPrepared.turned_off(assigns[:tenant_id]), fields),
      preview_running: false
    )
  end

  defp make_preview(%{assigns: %{request_mode: :prepared} = assigns} = socket, request) do
    fields = ReplayPrepared.redacted_fields(redacted_rows(assigns), request.body)
    socket = cancel_off(socket, :preview)

    if assigns.prepare_pipeline_id do
      asked = assigns |> prepare_ask() |> Map.merge(%{fields: fields, mask: mask(assigns)})

      socket
      |> assign(
        preview: assigns.preview || ReplayPrepared.pending(fields),
        preview_running: true
      )
      |> run_off(:preview, fn -> ReplayPrepared.preview(asked) end)
    else
      assign(socket,
        preview: ReplayPrepared.refused("Choose a pipeline first.", fields),
        preview_running: false
      )
    end
  end

  defp make_preview(%{assigns: assigns} = socket, request) do
    fields = ReplayPrepared.redacted_fields(redacted_rows(assigns), request.body)

    assign(socket,
      preview: ReplayPrepared.recorded(request, fields, mask(assigns)),
      preview_running: false
    )
  end

  defp mask(assigns) do
    %{
      enabled: assigns.masking_enabled,
      headers: assigns.mask_headers,
      query_params: assigns.mask_query_params,
      tenant_id: assigns[:tenant_id]
    }
  end

  # Switched off too: a pipeline can write a header the form does not send.
  defp redacted_rows(assigns) do
    for {place, rows} <- [header: assigns.headers, query: assigns.params],
        row <- rows,
        String.trim(row.key) != "" and redacted?(row),
        do: {place, String.trim(row.key)}
  end

  # The picker's list and the picked one's steps, read once for each.
  defp read_pipelines(%{assigns: %{request_mode: :prepared, prepare?: true} = assigns} = socket) do
    wanted = {assigns.prepare_pipeline_id, assigns.pipelines_rev, assigns.refreshes}

    if assigns.pipelines_read == wanted do
      socket
    else
      %{current_user: user, tenant_id: tenant_id} = viewer(socket)
      pipelines = ReplayPrepared.pipelines(user, tenant_id)
      picked = Enum.find(pipelines, &(&1.id == assigns.prepare_pipeline_id))

      assign(socket,
        pipelines: pipelines,
        pipeline_steps: ReplayPrepared.steps(picked && picked.id, user, tenant_id),
        pipelines_read: wanted
      )
    end
  end

  defp read_pipelines(socket), do: socket

  # In place of the response until there is one, and when asked back.
  defp shows_request?(%{simulator?: false}), do: false
  defp shows_request?(%{sending: true}), do: false
  defp shows_request?(%{show_request: true}), do: true
  defp shows_request?(assigns), do: assigns.response == nil and assigns.response_error == nil

  defp preview_note(%{request_mode: :prepared, prepare?: false}),
    do: "Choose As recorded to send the request without the pipeline."

  defp preview_note(%{request_mode: :prepared}),
    do: "A preview uses nothing up: a counter shows its next number."

  defp preview_note(assigns) do
    edited? =
      :erlang.phash2(form_request(assigns)) != assigns.opened_as or
        Enum.any?(assigns.headers ++ assigns.params, &(not &1.enabled))

    cond do
      match?({:request, _request}, assigns.source) -> "Sent as filled in."
      edited? -> "Sent as edited."
      match?({:saved, _id}, assigns.source) -> "Sent exactly as saved."
      assigns.body_truncated -> "Sent as recorded, with the part of the body that was kept."
      true -> "Sent exactly as recorded."
    end
  end

  # -- Save request ----------------------------------------------------------

  defp save_form(name), do: to_form(%{"name" => name}, as: :saved_request)

  defp may_save?(socket) do
    %{current_user: user, tenant_id: tenant_id} = viewer(socket)
    socket.assigns.save? and ReplaySaved.allowed?(user, tenant_id)
  end

  defp save_refused(socket) do
    Logger.warning(
      "[ReplayModal] Refused to save a request in tenant #{inspect(socket.assigns[:tenant_id])}"
    )

    message = "Requests cannot be saved in this tenant, or not by you."
    socket |> assign(save_form: nil, save_error: nil) |> notify_error(message)
  end

  defp save_request(socket, name) do
    %{current_user: user, tenant_id: tenant_id} = viewer(socket)
    saved = socket.assigns.saved

    with {:may, true} <- {:may, may_save?(socket)},
         :ok <- keepable(socket.assigns),
         attrs = saved_attrs(socket.assigns, name),
         {:ok, record} <- ReplaySaved.save(saved && saved.id, attrs, user, tenant_id) do
      socket
      |> assign(
        saved: %{id: record.id, name: record.name},
        save_form: nil,
        save_error: nil
      )
      |> notify_success(if(saved, do: "Saved request updated", else: "Request saved"))
    else
      {:may, false} ->
        save_refused(socket)

      # Lost since: what they peeked at is masked again.
      {:refused, :peeked} ->
        socket
        |> prepare_refused()
        |> assign(:save_error, "You are not allowed to see masked values any more.")

      {:refused, message} ->
        Logger.warning("[ReplayModal] Refused to save a request: #{message}")
        assign(socket, :save_error, message)

      # Logged where it failed.
      {:error, message} ->
        assign(socket, :save_error, message)
    end
  end

  defp saved_attrs(assigns, name) do
    prepared? = assigns.request_mode == :prepared

    %{
      name: name,
      method: assigns.method,
      mode: assigns.request_mode,
      pipeline_id: if(prepared?, do: assigns.prepare_pipeline_id),
      client_protocol: assigns.client_protocol,
      direction: exchange_direction(assigns) || :forward,
      send_mode: mode_atom(assigns.mode),
      record_exchange: assigns.record_exchange,
      reauthorize: assigns.reauthorize,
      # What is picked, a direct send's too: it goes in it once it is sent
      # through the proxy.
      environment_id: chosen_environment(%{assigns | mode: "proxy"}),
      source_exchange_id: assigns.exchange_id,
      content: %{
        url: outgoing_url(assigns),
        headers:
          for(
            row <- assigns.headers,
            String.trim(row.key) != "",
            do: %{name: String.trim(row.key), value: effective_value(row), enabled: row.enabled}
          ),
        body: if(outgoing_body(assigns) in [nil, ""], do: nil, else: outgoing_body(assigns))
      }
    }
  end

  # Whether the form can be kept as it is: a saved request is sent again
  # with its body compressed as its header says, and says nothing of a body
  # that was cut.
  defp keepable(%{request_mode: :prepared, prepare_pipeline_id: nil}),
    do: {:refused, "Choose a pipeline first."}

  defp keepable(assigns) do
    with nil <- unkept_body(assigns, outgoing_body(assigns)), do: masked_values_kept(assigns)
  end

  defp unkept_body(assigns, body) do
    cond do
      body_unsendable(assigns) in [:cut, :not_kept, :not_recorded] ->
        {:refused, copy_body_refusal(assigns)}

      assigns.body_truncated and body == assigns.body_original ->
        {:refused, "Only the first part of this body was recorded, so it is not saved."}

      still_compressed?(assigns, body) ->
        {:refused, "The recorded body could not be decompressed, so it is not saved."}

      true ->
        nil
    end
  end

  defp still_compressed?(%{body_decompressed: true}, _body), do: false
  defp still_compressed?(_assigns, body) when body in [nil, ""], do: false

  defp still_compressed?(assigns, body) do
    encoding =
      assigns.headers
      |> enabled_header_tuples()
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    encoding != "identity" and body == assigns.body_original
  end

  # Once saved, the saved URL is where the values behind the mask may go, and
  # they are masked by what the tenant masks when it is opened. So whoever may
  # not see them saves neither for another host, nor when they would no
  # longer be masked: either would give them the value. A row switched off
  # is saved too, and counts.
  defp masked_values_kept(assigns) do
    tenant_id = assigns[:tenant_id]
    recorded_url = assigns.exchange_record && assigns.exchange_record.url

    cond do
      MaskingAccess.unmasked?(assigns[:current_user], tenant_id) ->
        :ok

      anything_peeked?(assigns) ->
        {:refused, :peeked}

      not holds_recorded_masked_value?(assigns, recorded_url) ->
        :ok

      origin(outgoing_url(assigns)) != origin(recorded_url) ->
        {:refused,
         "Masked values are only saved for where they were recorded for, " <>
           "#{origin_label(recorded_url)}. Remove or override them to save this request for " <>
           "another host; a body with masked content cannot be saved for another host."}

      unmasked_once_saved?(assigns, tenant_id) ->
        {:refused,
         "This tenant no longer masks a value this request holds masked, so it is not saved. " <>
           "Open the request again."}

      true ->
        :ok
    end
  end

  defp holds_recorded_masked_value?(assigns, recorded_url) do
    on = fn rows -> Enum.map(rows, &%{&1 | enabled: true}) end

    sends_recorded_masked_value?(
      %{assigns | headers: on.(assigns.headers), params: on.(assigns.params)},
      recorded_url
    )
  end

  defp unmasked_once_saved?(assigns, tenant_id) do
    held? = fn row, names ->
      Map.get(row, :masked, false) and not Map.get(row, :override, false) and
        not masked_key?(row.key, true, names)
    end

    headers = Settings.get_mask_headers(tenant_id) || []
    query_params = Settings.get_mask_query_params(tenant_id) || []

    Enum.any?(assigns.headers, &held?.(&1, headers)) or
      Enum.any?(assigns.params, &held?.(&1, query_params)) or
      (assigns.body_lock == :masked and
         DataMasker.mask_body(assigns.body_original, tenant_id) == assigns.body_original)
  end

  # What Run is on: what the viewer picked, else what the page is of. The
  # live pipeline's page starts on the open request's draft the exchange ran,
  # if it did, else on the environment the exchange ran in, as the
  # Monitor's Replay does. The monitor asks only about an exchange that ran a
  # draft or the last saved version, and starts on it; nil for any other.
  defp choice(%{pipeline: nil} = assigns) do
    case run_options(assigns) do
      [] -> nil
      [%{choice: same} | _live] -> assigns.run_choice || same
    end
  end

  defp choice(%{run_choice: nil} = assigns), do: default_choice(assigns)
  defp choice(%{run_choice: choice}), do: choice

  defp default_choice(%{pipeline: %{request_draft: %{id: id}}}), do: {:draft, id}

  # Opened from a request's draft of a pipeline this one calls (`ReplayItem`).
  defp default_choice(%{pipeline: %{run_draft: id}}) when is_binary(id), do: {:draft, id}

  # Opened from a private pipeline: Live, whatever the exchange ran in.
  defp default_choice(%{pipeline: %{through: %{}}}), do: :live

  defp default_choice(assigns) do
    case recorded_draft(assigns) do
      nil -> recorded_choice(assigns)
      id -> {:draft, id}
    end
  end

  # The draft the exchange ran, while the pipeline still has one to run.
  defp recorded_draft(assigns) do
    draft = draft_fact(assigns)
    id = draft && draft[:request_id]
    if id != nil and Enum.any?(assigns.request_drafts, &(&1.id == id)), do: id
  end

  defp recorded_choice(assigns) do
    case if(reverse?(assigns), do: nil, else: recorded_environment(assigns)) do
      nil -> :live
      id -> {:environment, id}
    end
  end

  # What Run lists, `%{choice:, label:, environment?:}`: the draft the page is
  # of or the unsaved changes, the last saved version (the built-in Saved
  # environment), the live pipeline, the open requests' drafts, then the
  # tenant's own environments, one that follows saves too. With no pipeline:
  # what the exchange ran and Live, or nothing.
  defp run_options(%{pipeline: nil} = assigns) do
    same =
      case draft_fact(assigns) do
        %{ran: "draft"} ->
          for %{id: id, title: title} <- assigns.request_drafts,
              do: option({:draft, id}, "Draft in request: #{title}")

        %{ran: "saved"} ->
          if Enum.any?(assigns.environments, & &1.builtin),
            do: [option(:saved, "Last saved version")],
            else: []

        _live_or_refused ->
          []
      end

    if same == [], do: [], else: same ++ [option(:live, "What is live")]
  end

  defp run_options(assigns) do
    own = page_draft(assigns)

    this = if own, do: [option({:draft, own.id}, "This draft")], else: []

    unsaved =
      if own == nil and (assigns.draft? or assigns.run_choice == :unsaved),
        do: [option(:unsaved, "Unsaved changes")],
        else: []

    drafts =
      for %{id: id, title: title} <- assigns.request_drafts,
          own == nil or own.id != id,
          do: option({:draft, id}, "Draft in request: #{title}")

    {saved, named} = Enum.split_with(assigns.environments, & &1.builtin)
    saved = for %{id: id} <- saved, do: option({:environment, id}, "Last saved version")

    environments =
      for %{id: id, name: name, source: source} <- named do
        label = if source == :saves, do: "#{name} (last saved version)", else: name
        %{option({:environment, id}, label) | environment?: true}
      end

    this ++ unsaved ++ saved ++ [option(:live, "Live pipeline")] ++ drafts ++ environments
  end

  defp option(choice, label), do: %{choice: choice, label: label, environment?: false}

  defp run_value({:draft, id}), do: "draft:#{id}"
  defp run_value({:environment, id}), do: "environment:#{id}"
  defp run_value(choice), do: to_string(choice)

  defp page_draft(%{pipeline: %{request_draft: %{} = request}}), do: request
  defp page_draft(_assigns), do: nil

  # A draft always goes through the pipelines and is recorded, so neither is
  # asked; nor is it on a request's draft's page, where only what ran differs
  # between two sends.
  defp asks_way?(assigns), do: page_draft(assigns) == nil and not runs_draft?(assigns)

  # Said on a draft's send, and on one opened from a private pipeline.
  defp sent_for_real?(assigns),
    do: not asks_way?(assigns) or (through(assigns) != nil and assigns.mode == "proxy")

  defp runs_draft?(assigns), do: match?({:draft, _id}, choice(assigns)) or unsaved?(assigns)
  defp unsaved?(assigns), do: choice(assigns) == :unsaved

  # `{title, text}` when the exchange being repeated ran something else than
  # Live, or was refused, and this send does not do the same.
  defp draft_notice(assigns) do
    draft = draft_fact(assigns)

    cond do
      draft == nil or repeats?(draft, assigns) ->
        nil

      draft[:refused] ->
        {"This call was refused, so nothing ran on it",
         "This send goes without its Alternera-Draft header and runs #{runs_instead(assigns)}."}

      assigns.draft_elsewhere? ->
        {"#{draft_words(draft)} answered this exchange",
         "It is not a draft of this pipeline: Replay in Live sends through it again. " <>
           "This send runs #{runs_instead(assigns)}."}

      draft[:ran] == "draft" and not offered?(draft, assigns) ->
        {"The draft that answered this exchange is gone",
         "#{draft_words(draft)} was made live, discarded, or its request is closed. " <>
           "This send runs #{runs_instead(assigns)}."}

      true ->
        {"#{draft_words(draft)} answered this exchange",
         "This send does not run it: it runs #{runs_instead(assigns)}." <>
           pick_again(draft, assigns)}
    end
  end

  defp offered?(draft, assigns),
    do: Enum.any?(run_options(assigns), &(&1.choice == {:draft, draft[:request_id]}))

  defp runs_instead(%{mode: "direct"}), do: "no pipeline, going direct to the upstream"

  defp runs_instead(assigns) do
    case choice(assigns) do
      {:draft, id} -> "#{drafts_word(assigns, id)} of #{request_title(assigns, id)}"
      :unsaved -> "the unsaved changes"
      :saved -> "the last saved version"
      _live_or_environment -> runs_place(assigns)
    end
  end

  defp runs_place(assigns) do
    case Enum.find(assigns.environments, &(&1.id == serving_environment(assigns))) do
      nil -> "what is live"
      %{builtin: true} -> "the last saved version"
      %{name: name} -> "what #{name} serves"
    end
  end

  defp pick_again(draft, assigns) do
    if assigns.mode == "proxy" and
         (offered?(draft, assigns) or (draft[:ran] == "saved" and run_options(assigns) != [])),
       do: " Pick it under Run to send through it again.",
       else: ""
  end

  # `Last saved version` is the built-in environment on a pipeline's page.
  defp repeats?(draft, assigns) do
    case choice(assigns) do
      {:draft, id} -> id == draft[:request_id]
      :saved -> draft[:ran] == "saved"
      {:environment, id} -> draft[:ran] == "saved" and builtin?(assigns, id)
      _other -> false
    end
  end

  defp builtin?(assigns, id), do: Enum.any?(assigns.environments, &(&1.id == id and &1.builtin))

  defp drafts_word(assigns, id) do
    case offer(assigns, id) do
      %{called: [_ | _]} -> "the drafts"
      _its_own -> "the draft"
    end
  end

  # The request whose draft of the pipeline this send runs, nil for any other
  # and for one that only drafts what the pipeline calls.
  defp request_draft_id(assigns) do
    case choice(assigns) do
      {:draft, id} -> if own_draft?(assigns, id), do: id
      _other -> nil
    end
  end

  defp request_title(assigns, id) do
    [page_draft(assigns) | assigns.request_drafts]
    |> Enum.find_value("a request", &(&1 && &1.id == id && &1.title))
  end

  # Served in the app rather than by a listener: what a client could not ask
  # for, and all of it on a node that does not listen at that door.
  defp in_app?(%{pipeline: %{}, mode: "proxy"} = assigns) do
    assigns.run_choice != nil or runs_draft?(assigns) or
      not ReplayExecutor.listening?(exchange_direction(assigns))
  end

  # From the monitor, Live goes in by the listener as any replay there does.
  defp in_app?(%{mode: "proxy"} = assigns), do: choice(assigns) not in [nil, :live]
  defp in_app?(_assigns), do: false

  # nil leaves it to the site or the client.
  defp sent_environment(assigns) do
    cond do
      environment_picker?(assigns) -> {:chosen, chosen_environment(assigns)}
      assigns.mode != "proxy" or (assigns.pipeline == nil and not in_app?(assigns)) -> nil
      assigns.pipeline == nil -> repeated_on_site(assigns)
      match?({:environment, _id}, choice(assigns)) -> {:chosen, run_environment(assigns)}
      reverse?(assigns) -> nil
      true -> {:chosen, nil}
    end
  end

  defp repeated_on_site(assigns) do
    if id = recorded_environment(assigns), do: {:chosen, id}
  end

  defp ran_label(assigns) do
    if in_app?(assigns) do
      case choice(assigns) do
        {:draft, id} -> "ran #{drafts_word(assigns, id)}"
        :unsaved -> "ran the unsaved changes"
        :saved -> "ran the last saved version"
        :live -> "ran the live pipeline"
        {:environment, id} -> ran_in(Enum.find(assigns.environments, &(&1.id == id)))
      end
    end
  end

  defp ran_in(%{builtin: true}), do: "ran the last saved version"
  defp ran_in(%{name: name}), do: "ran in #{name}"
  defp ran_in(nil), do: "ran in an environment that is gone"

  defp put_environment(request, nil), do: request
  defp put_environment(request, environment), do: Map.put(request, :environment, environment)

  # The modal sends the recorded value of a masked row, and a body with
  # masked content as recorded, without the viewer ever seeing them. That is
  # only safe while the request goes where those values were recorded for: a
  # viewer who edits the URL to a server of their own would otherwise be sent
  # everything the masking hides. So a viewer who may not see masked values
  # gets them replayed to the recorded scheme, host and port only. Whoever may
  # see them could peek at them anyway, and replays anywhere.
  defp masked_values_destination(assigns) do
    recorded_url = assigns.exchange_record && assigns.exchange_record.url

    cond do
      MaskingAccess.unmasked?(assigns[:current_user], assigns[:tenant_id]) -> :ok
      not sends_recorded_masked_value?(assigns, recorded_url) -> :ok
      origin(outgoing_url(assigns)) == origin(recorded_url) -> :ok
      true -> {:refused, origin_label(recorded_url)}
    end
  end

  defp sends_recorded_masked_value?(assigns, recorded_url) do
    recorded_params =
      for row <- derive_params(recorded_url || "", assigns, []), do: {row.key, row.value}

    assigns.body_lock == :masked or
      Enum.any?(assigns.headers, &sends_recorded_value?/1) or
      Enum.any?(assigns.params, fn row ->
        # A value the viewer typed over the mask token in the URL is theirs.
        sends_recorded_value?(row) and {row.key, row.value} in recorded_params
      end)
  end

  defp sends_recorded_value?(row) do
    row.enabled and String.trim(row.key) != "" and Map.get(row, :masked, false) and
      not Map.get(row, :override, false)
  end

  # Scheme, host and port, with the scheme's default port filled in.
  defp origin(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(scheme) and is_binary(host) ->
        {String.downcase(scheme), String.downcase(host), port}

      _ ->
        nil
    end
  end

  defp origin(_), do: nil

  defp origin_label(url) do
    case origin(url) do
      {scheme, host, port} ->
        if port == URI.default_port(scheme),
          do: "#{scheme}://#{host}",
          else: "#{scheme}://#{host}:#{port}"

      nil ->
        "the recorded host"
    end
  end

  defp body_id_param(params), do: params["body_id"] || params["body-id"]

  defp displayable_content(body_id, socket) when is_binary(body_id) do
    cond do
      String.contains?(body_id, "probe") and socket.assigns.exchange_record != nil ->
        DataMasker.get_displayable_body_content(
          socket.assigns.exchange_record,
          body_scope(socket.assigns),
          "probe"
        )

      String.contains?(body_id, "response") and socket.assigns.response_record != nil ->
        DataMasker.get_displayable_body_content(
          socket.assigns.response_record,
          response_body_scope(socket.assigns),
          "response"
        )

      true ->
        nil
    end
  end

  defp displayable_content(_, _), do: nil

  defp json_has_nested?(text) do
    case Jason.decode(text) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _ -> false
    end
  end

  defp set_peeked(socket, "body", true) do
    if socket.assigns.body_lock == :masked do
      assign(socket,
        body_peeked: true,
        body_lock: nil,
        body: socket.assigns.body_original || ""
      )
    else
      socket
    end
  end

  # Masked again: the editor goes, and the replay sends the recorded body.
  defp set_peeked(socket, "body", false) do
    if socket.assigns.body_peeked do
      assign(socket, body_peeked: false, body_lock: :masked, body: "")
    else
      socket
    end
  end

  # The response of the replay that was sent: a masked header by its name,
  # and the body. The modal holds the response, so nothing is read; what is
  # peeked at is kept by ref in `:response_peeked`, from where the header
  # list and the body pane draw it.
  defp set_peeked(socket, "resp_header:" <> name = ref, true) do
    case Map.fetch(socket.assigns.response_headers_stored, name) do
      {:ok, value} ->
        update(socket, :response_peeked, &Map.put(&1, ref, value))

      :error ->
        Logger.warning("[ReplayModal] Ignoring a peek at response header #{inspect(name)}")
        socket
    end
  end

  defp set_peeked(socket, "resp_body" = ref, true) do
    record = socket.assigns.response_record

    case record && DataMasker.get_displayable_body_content(record, :unmasked, "response") do
      {:ok, :text, stored} ->
        socket
        |> update(:response_peeked, &Map.put(&1, ref, stored))
        |> swap_response_body(stored)

      other ->
        Logger.warning(
          "[ReplayModal] Ignoring a peek at the response body: no text body (#{inspect(other)})"
        )

        socket
    end
  end

  defp set_peeked(socket, "resp_" <> _rest = ref, false) do
    socket = update(socket, :response_peeked, &Map.delete(&1, ref))
    record = socket.assigns.response_record
    tenant_id = socket.assigns[:tenant_id]

    with "resp_body" <- ref,
         %{} <- record,
         {:ok, :text, masked} <-
           DataMasker.get_displayable_body_content(record, tenant_id, "response") do
      swap_response_body(socket, masked)
    else
      _header_or_no_body -> socket
    end
  end

  defp set_peeked(socket, ref, peeked?) do
    with [field, index] when field in ["params", "headers"] <- String.split(ref, ":", parts: 2),
         {index, ""} <- Integer.parse(index) do
      key = if field == "params", do: :params, else: :headers
      rows = List.update_at(Map.fetch!(socket.assigns, key), index, &peek_row(&1, peeked?))

      socket
      |> assign(key, rows)
      |> then(fn socket ->
        # The URL field shows a param as its row does.
        if key == :params,
          do: assign(socket, url: rebuild_url(socket.assigns.url, rows)),
          else: socket
      end)
    else
      _other ->
        Logger.warning("[ReplayModal] Ignoring a peek at #{inspect(ref)}: not a row of the modal")
        socket
    end
  end

  # A peeked row is an ordinary row that remembers it stands for a masked
  # value; hiding it makes it a masked row again, holding what it held.
  defp peek_row(row, true) do
    if Map.get(row, :masked, false) do
      row
      |> Map.merge(%{masked: false, peeked: true})
      |> Map.replace(:override, false)
      |> Map.replace(:override_value, "")
    else
      row
    end
  end

  defp peek_row(row, false) do
    if peeked?(row), do: Map.merge(row, %{masked: true, peeked: false}), else: row
  end

  defp empty_row,
    do: %{key: "", value: "", enabled: true, masked: false, override: false, override_value: ""}

  # Merges indexed form rows (%{"0" => %{"key" => ..., ...}}) back into the
  # ordered row list. The previous rows are the source of truth for anything
  # rendered as a disabled (un-submitted) input:
  #   * masked, not overridden — key+value disabled; only the checkbox submits.
  #   * masked, overridden — key disabled; the value input submits the new secret
  #     (into `override_value`; the recorded `value` is never touched).
  #   * editable — key+value submit.
  # Unchecked checkboxes are absent from form params; a fully absent index is a
  # masked-not-overridden row with its checkbox unchecked.
  defp parse_rows(rows, previous)
  defp parse_rows(nil, previous), do: previous

  defp parse_rows(rows, previous) when is_map(rows) do
    previous
    |> Enum.with_index()
    |> Enum.map(fn {prev, index} ->
      merge_form_row(prev, Map.get(rows, Integer.to_string(index)))
    end)
  end

  defp merge_form_row(prev, nil), do: %{prev | enabled: false}

  defp merge_form_row(prev, row) do
    cond do
      Map.get(prev, :masked, false) and Map.get(prev, :override, false) ->
        %{prev | override_value: row["value"] || "", enabled: row["enabled"] == "true"}

      Map.get(prev, :masked, false) ->
        %{prev | enabled: row["enabled"] == "true"}

      true ->
        merge_editable_row(prev, row)
    end
  end

  defp merge_editable_row(prev, row) do
    key = row["key"] || ""
    value = row["value"] || ""

    updated = %{prev | key: key, value: value, enabled: row["enabled"] == "true"}

    # An edited pair loses its raw wire form — it gets re-encoded on send
    # (`outgoing_param/1`). Only meaningful for param rows; header rows never
    # carry :raw.
    if key != prev.key or value != prev.value do
      Map.put(updated, :raw, nil)
    else
      updated
    end
  end

  # An HTTP/1.1 replay sends the Host header as it is, so an edited URL host
  # would still reach the recorded one: a Host row that still names the host
  # the URL had (`authority`, the last one it followed) takes the new URL's
  # host. A Host edited to something else, or masked, stays as it is. While
  # the URL has no host (mid-edit) nothing changes, and the host followed is
  # kept for the next edit. Returns the rows and the host followed now.
  # Public for unit tests (like `outgoing_url/1`); not part of any API.
  @doc false
  def follow_host(headers, authority, url) do
    case url_authority(url) do
      nil ->
        {headers, authority}

      new when new == authority ->
        {headers, authority}

      new ->
        rows =
          Enum.map(headers, fn row ->
            if host_row_naming?(row, authority), do: %{row | value: new}, else: row
          end)

        {rows, new}
    end
  end

  defp host_row_naming?(_row, nil), do: false

  defp host_row_naming?(row, authority) do
    not Map.get(row, :masked, false) and
      String.downcase(String.trim(row.key)) == "host" and
      String.downcase(String.trim(row.value)) == String.downcase(authority)
  end

  # The URL's host as a Host header names it: with the port when it is not
  # the scheme's default. Nil when the URL has no host yet.
  # Public for `ReplayPrepared`, which lets a Host follow a pipeline's URL.
  @doc false
  def url_authority(url) do
    uri = URI.parse(url || "")

    cond do
      uri.host in [nil, ""] -> nil
      uri.port in [nil, URI.default_port(uri.scheme || "")] -> uri.host
      true -> "#{uri.host}:#{uri.port}"
    end
  end

  defp enabled_header_tuples(rows) do
    for row <- rows,
        row.enabled,
        String.trim(row.key) != "",
        do: {String.trim(row.key), effective_value(row)}
  end

  # The value actually sent: an overridden masked row sends what the user typed;
  # everything else sends its (recorded or edited) value.
  defp effective_value(row) do
    if Map.get(row, :masked, false) and Map.get(row, :override, false) do
      Map.get(row, :override_value, "")
    else
      row.value
    end
  end

  defp mode_atom("direct"), do: :direct
  defp mode_atom(_), do: :proxy

  # Whether THIS replay will be persisted as a new exchange: only proxy mode
  # with the record checkbox on. Direct mode never records.
  defp will_record?(%{mode: "proxy"} = assigns), do: recorded?(assigns)
  defp will_record?(_), do: false

  # Asked for only through the forward door, and not for a draft.
  defp record_box?(assigns), do: not reverse?(assigns) and asks_way?(assigns)
  defp recorded?(assigns), do: not record_box?(assigns) or assigns.record_exchange

  defp exchange_direction(%{exchange_record: %{} = exchange}), do: Map.get(exchange, :direction)

  defp exchange_direction(%{request_direction: direction}) when not is_nil(direction),
    do: direction

  defp exchange_direction(_assigns), do: nil

  defp reverse?(assigns), do: exchange_direction(assigns) == :reverse

  defp replay_summary_label(%{ran: ran, recorded: recorded?}) when is_binary(ran),
    do: ran <> if(recorded?, do: " — recorded as a new exchange", else: " — not recorded")

  defp replay_summary_label(%{mode: "direct"}), do: "sent directly to upstream — not recorded"

  defp replay_summary_label(%{reverse: true}),
    do: "sent through the reverse site — recorded if the tenant records it"

  defp replay_summary_label(%{recorded: true}), do: "recorded as a new exchange"
  defp replay_summary_label(_), do: "replayed through the proxy — not recorded"

  defp outgoing_body(%{body_lock: nil, body: body}), do: body
  defp outgoing_body(%{body_original: body}), do: body

  # The editor holds the body in the DEcompressed domain when the recorded
  # request carried a supported `content-encoding` (see `inflate_request_body/2`),
  # so the wire payload must be compressed back to match the content-encoding
  # header actually being sent — including a user-edited body, and including an
  # edited/re-chosen encoding value. A body that could NOT be inflated is still
  # raw wire bytes and is sent untouched; disabling/removing the header sends
  # the body uncompressed. A compression failure aborts the send: silently
  # sending plaintext under a content-encoding header would corrupt the request.
  # Public for unit tests (like `resolve_outgoing_headers/5`); not part of any API.
  @doc false
  @spec outgoing_wire_body(binary() | nil, [{String.t(), String.t()}], boolean()) ::
          {:ok, binary() | nil} | {:error, String.t()}
  def outgoing_wire_body(body, _headers, false), do: {:ok, body}
  def outgoing_wire_body(body, _headers, _decompressed?) when body in [nil, ""], do: {:ok, body}

  def outgoing_wire_body(body, headers, true) do
    encoding =
      headers
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    case encoding do
      "identity" ->
        {:ok, body}

      _ ->
        case Compression.compress(body, encoding) do
          {:ok, compressed} ->
            {:ok, compressed}

          {:error, reason} ->
            Logger.warning(
              "[ReplayModal] Failed to #{encoding}-compress the outgoing request body: " <>
                inspect(reason)
            )

            {:error, "Cannot compress the request body as #{encoding} — replay not sent"}
        end
    end
  end

  # Derive query-param rows from the URL. The URL field DISPLAYS masked params
  # as the mask token (see `rebuild_url/2`), never the recorded secret, so when
  # the parsed value is still the mask token we restore the real value from the
  # previous rows rather than overwriting it. A user who types a real value over
  # the token in the URL overrides it (the parsed value is then used as-is).
  #
  # Each row also carries `raw` — the verbatim "key=value" substring the pair
  # arrived with (recorded wire bytes on load, the user's literal typing on URL
  # edits). `outgoing_url/1` re-emits it untouched: re-encoding a query nobody
  # edited breaks picky upstreams (OData rejects `+` for space — one upstream
  # answers "The URI is malformed"). When the decoded value is unchanged from
  # the previous row, the previous `raw` wins — the display URL re-encodes
  # values, so a path-only edit must not launder the query through display
  # encoding.
  # Public for unit tests (like `resolve_outgoing_headers/5`); not part of any API.
  @doc false
  def derive_params(url, assigns, prev_params) do
    case URI.parse(url).query do
      nil ->
        []

      query ->
        try do
          # Track each key's occurrence index so a repeated key (?x=A&x=B) pairs
          # its Nth occurrence with the Nth previous row of that key — matching
          # by key alone would collapse every occurrence onto the first row and
          # silently drop the later values' real (masked) content.
          query
          |> String.split("&")
          |> Enum.reject(&(&1 == ""))
          |> Enum.map_reduce(%{}, fn raw_pair, seen ->
            {raw_key, _raw_value} = split_raw_pair(raw_pair)
            key = URI.decode_www_form(raw_key)
            occurrence = Map.get(seen, key, 0)
            row = derive_param_row(raw_pair, assigns, prev_params, occurrence)
            {row, Map.put(seen, key, occurrence + 1)}
          end)
          |> elem(0)
        rescue
          _ -> []
        end
    end
  end

  defp derive_param_row(raw_pair, assigns, prev_params, occurrence) do
    {raw_key, raw_value} = split_raw_pair(raw_pair)
    key = URI.decode_www_form(raw_key)
    value = URI.decode_www_form(raw_value || "")
    prev = prev_param(prev_params, key, occurrence)
    # A param the viewer is peeking at stays an ordinary row while the URL
    # around it is edited.
    peeked? = prev != nil and peeked?(prev)

    masked =
      not peeked? and masked_key?(key, assigns.masking_enabled, assigns.mask_query_params)

    {real_value, raw} = resolve_param_value(masked, value, prev, raw_pair)

    row = %{key: key, value: real_value, enabled: true, masked: masked, raw: raw}
    if peeked?, do: Map.put(row, :peeked, true), else: row
  end

  defp split_raw_pair(raw_pair) do
    case String.split(raw_pair, "=", parts: 2) do
      [k] -> {k, nil}
      [k, v] -> {k, v}
    end
  end

  defp resolve_param_value(masked, value, prev, raw_pair) do
    cond do
      masked and value == mask_token() ->
        {(prev && prev.value) || "", prev && Map.get(prev, :raw)}

      prev != nil and prev.value == value ->
        {value, Map.get(prev, :raw) || raw_pair}

      true ->
        {value, raw_pair}
    end
  end

  # Returns the Nth (0-based) previous row with this key, so duplicate keys are
  # matched positionally rather than all collapsing onto the first.
  defp prev_param(prev_params, key, occurrence) do
    prev_params
    |> Enum.filter(fn p -> p.key == key end)
    |> Enum.at(occurrence)
  end

  # Builds the URL shown in the field: masked param values render as the literal
  # mask token (not the recorded secret). Built by hand rather than via
  # URI.encode_query so the token shows as "**********" instead of percent-
  # encoded "%2A..."; the token round-trips cleanly through URI.query_decoder
  # in `derive_params/3`. Real values live in the rows and are reconstructed for
  # the wire by `outgoing_url/1`.
  defp rebuild_url(url, params) do
    uri = URI.parse(url)
    rows = for %{key: key, enabled: true} = row <- params, key != "", do: row

    query =
      case rows do
        [] -> nil
        _ -> Enum.map_join(rows, "&", &display_param_pair/1)
      end

    URI.to_string(%{uri | query: query})
  end

  defp display_param_pair(%{key: key, masked: true}),
    do: URI.encode_www_form(key) <> "=" <> mask_token()

  defp display_param_pair(%{key: key, value: value}),
    do: URI.encode_www_form(key) <> "=" <> URI.encode_www_form(value)

  # The URL actually sent: real query-param values (including masked ones, which
  # are masked only for display), spliced onto the edited scheme/host/path.
  # Untouched pairs re-emit their raw wire form verbatim; only edited/new pairs
  # are encoded, RFC 3986-style (%20 for space — `URI.encode_query/1`'s
  # www-form `+` breaks OData upstreams).
  # Public for unit tests (like `resolve_outgoing_headers/5`); not part of any API.
  @doc false
  def outgoing_url(%{url: url, params: params}) do
    uri = URI.parse(url)

    query =
      case for %{key: key, enabled: true} = row <- params, key != "", do: outgoing_param(row) do
        [] -> nil
        pairs -> Enum.join(pairs, "&")
      end

    URI.to_string(%{uri | query: query})
  end

  defp outgoing_param(row) do
    raw = Map.get(row, :raw)
    overridden? = Map.get(row, :masked, false) and Map.get(row, :override, false)

    if raw != nil and not overridden? do
      raw
    else
      URI.encode_query([{row.key, effective_value(row)}], :rfc3986)
    end
  end

  # Synthesizes an HttpExchange-shaped map so the shared body_display pipeline
  # (masking, prettify controls, hex preview) renders the in-memory replay
  # response. A fresh id per replay remounts the BodyDisplay hook so stale
  # prettified state can't leak between sends.
  # Public for unit tests (like `resolve_outgoing_headers/5`); not part of any API.
  @doc false
  @spec build_response_record(%{body: binary() | nil, headers: [{String.t(), String.t()}]}) ::
          map() | nil
  def build_response_record(%{body: body} = response) when is_binary(body) and body != "" do
    {body, decompressed?} = maybe_decompress(body, response.headers)
    text? = String.valid?(body)
    {display_body, preview_truncated} = truncate_preview(body, text?)

    %{
      id: "replay-#{System.unique_integer([:positive])}",
      response_storage_type: if(text?, do: :inline_text, else: :inline_binary),
      response_text_body: if(text?, do: display_body),
      response_binary_body: if(!text?, do: body),
      response_content_type:
        HeaderUtils.get_header_case_insensitive(response.headers, "content-type"),
      response_body_size: byte_size(body),
      response_is_truncated: false,
      response_body_decompressed: decompressed?,
      preview_truncated: preview_truncated
    }
  end

  def build_response_record(_response), do: nil

  # The Expected panel's checks of a Try's response against its example
  # (`ApiDefinitions.ExampleExpect`), on the body as it reads (inflated as
  # it is shown); none for a request no example opened.
  defp example_checks(%{expected: %{} = expected}, response) do
    {body, _inflated?} = maybe_decompress(response.body || "", response.headers)

    ExampleExpect.compare(expected, %{
      status: response.status,
      content_type: HeaderUtils.get_header_case_insensitive(response.headers, "content-type"),
      body: body
    })
  end

  defp example_checks(_example, _response), do: []

  # Recorded exchanges store the body already inflated (the recording pipeline
  # decompresses before storage), but the in-memory replay response is raw wire
  # bytes — inflate here so a gzip/br/zstd JSON body renders as text instead of
  # a hex dump. On any failure (unsupported encoding, corrupt data, output over
  # the cap) the raw body is shown as before.
  defp maybe_decompress(body, headers) do
    encoding =
      headers
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    case encoding do
      "identity" ->
        {body, false}

      _ ->
        case Compression.decompress_capped(body, encoding, @max_decompressed_body_bytes) do
          {:ok, inflated} ->
            {inflated, true}

          {:error, reason} ->
            Logger.warning(
              "[ReplayModal] Failed to decompress #{encoding} replay response body " <>
                "(#{byte_size(body)} B): #{inspect(reason)}; showing raw body"
            )

            {body, false}
        end
    end
  end

  defp truncate_preview(body, true) when byte_size(body) > @max_displayed_response_bytes do
    {valid_utf8_prefix(binary_part(body, 0, @max_displayed_response_bytes)), true}
  end

  defp truncate_preview(body, _text?), do: {body, false}

  # Drop up to 3 trailing bytes so a byte-boundary cut doesn't end mid-codepoint.
  #
  # The winning candidate is detached before it leaves: it is assigned to
  # `response_record` and sits in the LiveView's socket assigns for as long as
  # the operator leaves the modal open, and as a sub-binary it would hold the
  # whole decompressed body (up to @max_decompressed_body_bytes) there with it.
  defp valid_utf8_prefix(bin) do
    0..3
    |> Enum.find_value(bin, fn drop ->
      candidate = binary_part(bin, 0, byte_size(bin) - drop)
      if String.valid?(candidate), do: candidate
    end)
    |> BinarySlice.detach()
  end

  # Folds the response header tuples into a display map (original casing,
  # Set-Cookie kept as a list, other duplicates comma-joined) and masks values
  # the same way the exchange views do: one mask token for a header, however
  # many values it has.
  defp response_headers_for_display(headers, assigns) when is_list(headers) do
    mask = mask_token()

    headers
    |> fold_response_headers()
    |> Map.new(fn {key, value} ->
      if masked_key?(key, assigns.masking_enabled, assigns.mask_headers),
        do: {key, mask},
        else: {key, value}
    end)
  end

  defp response_headers_for_display(_, _), do: %{}

  defp fold_response_headers(headers) when is_list(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      lower = String.downcase(k)
      existing = Enum.find(Map.keys(acc), fn ek -> String.downcase(ek) == lower end)

      cond do
        lower == "set-cookie" ->
          key = existing || k

          Map.update(acc, key, [v], fn
            ex when is_list(ex) -> ex ++ [v]
            ex -> [ex, v]
          end)

        existing ->
          Map.update!(acc, existing, &(&1 <> ", " <> v))

        true ->
          Map.put(acc, k, v)
      end
    end)
  end

  defp fold_response_headers(_headers), do: %{}

  defp enabled_count(rows), do: Enum.count(rows, & &1.enabled)

  # Matches the standard text-input styling used across the app's filter bars.
  defp input_class do
    "alternera-input h-[38px] text-sm"
  end

  defp unsafe_method?(method), do: method not in @safe_methods

  # When the exchange the form opened on was recorded (its UUIDv7 says).
  defp source_time(%{id: id}, user) do
    case FlowExecutions.exchange_time(id) do
      %DateTime{} = at -> LastMatch.absolute_time(at, user)
      nil -> "the recorded request"
    end
  end

  defp run_details(execution, user) do
    [
      Map.get(execution, :pipeline_revision) && "revision #{execution.pipeline_revision}",
      Map.get(execution, :inserted_at) &&
        LastMatch.absolute_time(execution.inserted_at, user),
      Map.get(execution, :execution_time_us) && format_us(execution.execution_time_us)
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" · ")
  end

  defp other_names(others) do
    others
    |> Enum.map(fn other ->
      case Map.get(other, :pipeline) do
        %{name: name} when is_binary(name) -> name
        _not_loaded -> to_string(other.pipeline_id)
      end
    end)
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp tab_class(tab, active_tab) do
    base = "px-3 py-1.5 text-sm font-medium rounded-md focus:outline-none"

    if tab == active_tab do
      [base, "alternera-pill-blue"]
    else
      [
        base,
        "text-gray-600 dark:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-700"
      ]
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} data-replay-fill class="flex h-full min-h-0 flex-col">
      <div :if={@pipeline} class="mb-3 flex shrink-0 flex-wrap items-center gap-2">
        <.pipeline_source
          pipeline={@pipeline}
          exchange_record={@exchange_record}
          copy_at={@copy_at}
          current_user={assigns[:current_user]}
          dom_prefix={@dom_prefix}
        />
      </div>
      {replay_body(assigns)}
    </div>
    """
  end

  attr :pipeline, :map, required: true
  attr :exchange_record, :map, required: true
  attr :copy_at, :any, required: true
  attr :current_user, :any, required: true
  attr :dom_prefix, :string, required: true

  # Which pipeline this is about and what it started from,
  # above the form.
  defp pipeline_source(assigns) do
    ~H"""
    <.alternera_badge id={@dom_prefix <> "replay-pipeline-pill"} color="indigo">
      {@pipeline.name}
    </.alternera_badge>
    <span
      :if={@exchange_record}
      id={@dom_prefix <> "replay-pipeline-source"}
      class="text-sm text-gray-500 dark:text-gray-300"
    >
      <%= if @copy_at do %>
        from the stored copy of {LastMatch.absolute_time(@copy_at, @current_user)}
      <% else %>
        from execution of {source_time(@exchange_record, @current_user)}
      <% end %>
    </span>
    """
  end

  attr :example, :map, required: true
  attr :id, :string, required: true

  # What an example's Try opened (`open_request`'s `example`): its key and
  # summary, and what the request could not be filled in with.
  defp example_note(assigns) do
    ~H"""
    <.callout
      id={@id}
      kind={if(@example.gaps == [], do: :info, else: :warning)}
      size={:sm}
      class="mb-3 shrink-0"
    >
      <:title>
        Example <span class="font-mono">{@example.key}</span>
        of <span class="font-mono">{@example.operation}</span>
      </:title>
      <p :if={@example.summary}>{@example.summary}</p>
      <p :if={@example[:description]} id={@id <> "-description"} class="whitespace-pre-line">
        {@example.description}
      </p>
      <div :if={@example.gaps != []} id={@id <> "-gaps"}>
        <p>Fill in before sending:</p>
        <ul class="list-disc pl-5">
          <li :for={gap <- @example.gaps}>{gap}</li>
        </ul>
      </div>
    </.callout>
    """
  end

  attr :id, :string, required: true
  attr :expected, :map, required: true
  attr :checks, :list, required: true

  # What an example's Try expects back (`ApiDefinitions.ExampleExpect`):
  # the responses it lists, and after a send one pill per check, its
  # outcome in words and in the colour-blind-safe pair (sky for a pass,
  # orange for a failure, gray for what is information only).
  defp expected_panel(assigns) do
    ~H"""
    <div id={@id} class="mb-3 shrink-0 text-sm">
      <div class="flex flex-wrap items-center gap-2">
        <span class="font-medium text-gray-700 dark:text-gray-200">Expected</span>
        <span
          :for={{entry, index} <- Enum.with_index(@expected.responses)}
          id={"#{@id}-response-#{index}"}
          class="font-mono text-xs text-gray-600 dark:text-gray-300"
        >
          {entry["status"]}{if(entry["mediaType"], do: " · #{entry["mediaType"]}")}
        </span>
      </div>
      <ul :if={@checks != []} id={@id <> "-checks"} class="mt-2 flex flex-col gap-1">
        <li :for={check <- @checks} id={"#{@id}-check-#{check.check}"} class="flex gap-2">
          <.alternera_badge color={check_colour(check.outcome)} class="shrink-0">
            {check_word(check.outcome)}
          </.alternera_badge>
          <span class="text-gray-700 dark:text-gray-200">{check.text}</span>
        </li>
      </ul>
    </div>
    """
  end

  defp check_colour(:pass), do: "sky"
  defp check_colour(:fail), do: "orange"
  defp check_colour(:info), do: "gray"

  defp check_word(:pass), do: "As expected"
  defp check_word(:fail), do: "Not expected"
  defp check_word(:info), do: "Note"

  # The two columns.
  defp replay_body(assigns) do
    ~H"""
    <div :if={@load_error} class="text-sm text-red-600 dark:text-red-400">
      {@load_error}
    </div>

    <.example_note :if={!@load_error && @example} example={@example} id={"#{@id}-example"} />

    <div
      :if={!@load_error}
      id={"#{@id}-columns"}
      phx-hook="ReplayLayout"
      data-replay-scope
      class="alternera-replay-columns min-h-80 flex-1 pb-14"
    >
      <%!-- Request column --%>
      <div class="pr-4 h-full overflow-y-auto" data-replay-request>
        <h3 class="flex items-center gap-2 font-semibold text-gray-900 dark:text-white border-b pb-2 mb-4">
          Request <%!-- Recorded traffic direction of the source exchange (feature 026) --%>
          <.direction_badge
            :if={@source && Alternera.Proxy.SiteCache.installation_enabled?()}
            direction={exchange_direction(assigns) || :forward}
          />
          <span
            :if={@simulator? && @saved}
            id={"#{@id}-saved-name"}
            class="min-w-0 truncate font-normal text-sm text-gray-700 dark:text-gray-200"
            title={@saved.name}
          >
            {@saved.name}
          </span>
          <button
            :if={@save? && @may_save && @saved}
            id={"#{@id}-rename"}
            type="button"
            phx-click="open_save_request"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Rename the saved request"
            title="Rename"
          >
            <.icon name="hero-pencil-square" class="w-4 h-4" />
          </button>
        </h3>

        <ReplaySaved.name_form
          :if={@save_form}
          id={"#{@id}-save-form"}
          form={@save_form}
          rename={@saved != nil}
          target={@myself}
        />
        <.callout
          :if={@save_error}
          id={"#{@id}-save-error"}
          kind={:warning}
          size={:sm}
          class="mb-3"
        >
          <:title>Not saved</:title>
          {@save_error}
        </.callout>

        <form
          id={"#{@id}-form"}
          phx-change="form_changed"
          phx-submit="send_replay"
          phx-target={@myself}
        >
          <%!-- Method + URL + Send --%>
          <%!-- Send takes the next line before the URL gets too short to
               read, as in a split Workbench pane. --%>
          <div class="flex flex-wrap items-stretch gap-2">
            <select
              name="method"
              aria-label="HTTP method"
              class={[input_class(), "w-28 font-medium"]}
            >
              <option
                :for={method <- Alternera.Proxy.ReplayExecutor.known_methods()}
                value={method}
                selected={method == @method}
              >
                {method}
              </option>
            </select>

            <input
              type="text"
              name="url"
              value={@url}
              autocomplete="off"
              spellcheck="false"
              placeholder="https://example.com/path?key=value"
              class={[input_class(), "flex-[1_1_12rem] min-w-0 font-mono"]}
            />

            <button
              type="submit"
              id={"#{@id}-send"}
              phx-hook="ReplaySend"
              title="Send (Ctrl+↵)"
              disabled={@sending || @url == ""}
              class={[
                "alternera-btn alternera-btn-primary min-w-28",
                @sending && "hidden"
              ]}
            >
              <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1.5" /> Send
            </button>

            <%!-- Two buttons rather than one that flips: this one must not
                 submit, and Send and its hook stay in the DOM while hidden. --%>
            <button
              :if={@sending}
              id={"#{@id}-cancel"}
              type="button"
              phx-click="cancel_replay"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary min-w-28"
            >
              <.icon name="hero-stop" class="w-4 h-4 mr-1.5" /> Cancel
            </button>

            <button
              :if={@save? && @may_save}
              id={"#{@id}-save"}
              type="button"
              phx-click={if(@saved, do: "save_changes", else: "open_save_request")}
              phx-target={@myself}
              disabled={@url == ""}
              class="alternera-btn alternera-btn-secondary"
            >
              {if @saved, do: "Save changes", else: "Save request"}
            </button>
          </div>

          <ReplayPrepared.mode_control
            :if={@prepare? || @request_mode == :prepared}
            id={"#{@id}-mode"}
            mode={@request_mode}
            permitted={@prepare_permitted}
            off={if(!@prepare?, do: ReplayPrepared.turned_off(@tenant_id))}
            target={@myself}
          />

          <%!-- Send-via mode + record toggle --%>
          <div class="mt-3 flex flex-wrap items-center gap-x-5 gap-y-2 text-sm">
            <label
              :if={@mode == "proxy" and run_options(assigns) != []}
              class="flex items-center gap-2"
            >
              <span class="text-gray-600 dark:text-gray-300">Run</span>
              <select
                id={@dom_prefix <> "replay-run"}
                name="run"
                class={[input_class(), "py-1.5 font-medium max-w-72"]}
              >
                <option
                  :for={option <- run_options(assigns)}
                  :if={!option.environment?}
                  value={run_value(option.choice)}
                  selected={choice(assigns) == option.choice}
                >
                  {option.label}
                </option>
                <optgroup
                  :if={Enum.any?(run_options(assigns), & &1.environment?)}
                  label="Environments"
                >
                  <option
                    :for={option <- run_options(assigns)}
                    :if={option.environment?}
                    value={run_value(option.choice)}
                    selected={choice(assigns) == option.choice}
                  >
                    {option.label}
                  </option>
                </optgroup>
              </select>
            </label>

            <label :if={asks_way?(assigns)} class="flex items-center gap-2">
              <span class="text-gray-600 dark:text-gray-300">Send via</span>
              <select
                name="mode"
                class={[input_class(), "py-1.5 font-medium"]}
              >
                <option value="proxy" selected={@mode == "proxy"}>
                  {if reverse?(assigns), do: "Through the reverse site", else: "Through proxy"}
                </option>
                <option value="direct" selected={@mode == "direct"}>Direct to upstream</option>
              </select>
            </label>

            <label
              :if={record_box?(assigns)}
              class={[
                "flex items-center gap-2",
                @mode == "direct" && "opacity-50 cursor-not-allowed"
              ]}
            >
              <input
                type="checkbox"
                name="record_exchange"
                value="true"
                checked={@mode == "proxy" && @record_exchange}
                disabled={@mode == "direct"}
                class="alternera-check"
              />
              <span class="text-gray-600 dark:text-gray-300">Record this replay</span>
            </label>

            <label
              :if={environment_picker?(assigns)}
              class="flex items-center gap-2"
            >
              <span class="text-gray-600 dark:text-gray-300">Environment</span>
              <select
                id={@dom_prefix <> "replay-environment"}
                name="environment"
                class={[input_class(), "py-1.5"]}
              >
                <option value="" selected={chosen_environment(assigns) == nil}>None</option>
                <option
                  :for={environment <- @environments}
                  value={environment.id}
                  selected={chosen_environment(assigns) == environment.id}
                >
                  {environment.name}{if environment.source == :saves, do: " (last saved version)"}
                </option>
              </select>
            </label>

            <span :if={@mode == "direct"} class="text-xs text-gray-600 dark:text-gray-300">
              <%= if @prepare? && @request_mode == :prepared do %>
                Bypasses the proxy — no pipelines but the one below, no mocks or recording.
              <% else %>
                Bypasses the proxy — no pipelines, mocks, or recording.
              <% end %>
            </span>
          </div>

          <%!-- The exchange ran a draft or was refused, and this send differs. --%>
          <.callout
            :if={notice = draft_notice(assigns)}
            id={@dom_prefix <> "replay-draft-callout"}
            kind={:warning}
            size={:sm}
            class="mt-3"
          >
            <:title>{elem(notice, 0)}</:title>
            {elem(notice, 1)}
          </.callout>

          <%!-- What a draft's send does, from the monitor. --%>
          <.callout
            :if={@pipeline == nil and (runs_draft?(assigns) or choice(assigns) == :saved)}
            id={@dom_prefix <> "replay-runs-draft-callout"}
            kind={:warning}
            size={:sm}
            class="mt-3"
          >
            <:title>Sent for real: the systems the pipelines call are called</:title>
            {runs_what(assigns)} No token is needed.
          </.callout>

          <%!-- What this send does, on a pipeline's page. --%>
          <.callout
            :if={@pipeline}
            id={@dom_prefix <> "replay-pipeline-callout"}
            kind={if(unsafe_method?(@method) or sent_for_real?(assigns), do: :warning, else: :info)}
            size={:sm}
            class="mt-3"
          >
            <:title :if={sent_for_real?(assigns)}>
              Sent for real: the systems the pipelines call are called
            </:title>
            <:title :if={unsafe_method?(@method) and !sent_for_real?(assigns)}>
              {@method} reaches the real upstream
            </:title>
            <%= if @mode == "direct" do %>
              Sent direct: no pipeline runs on it.
            <% else %>
              {runs_what(assigns)}
              <span :for={text <- not_run(assigns)}>{text}</span>
              <span :if={@draft? and !page_draft(assigns) and !unsaved?(assigns)}>
                {if through(assigns), do: "Your draft of #{@pipeline.name}", else: "Your draft"} is not live: pick Unsaved changes under Run to send through it.
              </span>
              <span :if={(@draft? and page_draft(assigns)) && runs_draft?(assigns)}>
                There are changes not saved yet: Save first to send through them.
              </span>
            <% end %>
          </.callout>

          <%!-- Host-bound auth-profile match indicator (025 FR-020/FR-022/FR-023) --%>
          <div
            :if={@auth_profile_match}
            id={@dom_prefix <> "replay-auth-indicator"}
            class="mt-3 flex items-center gap-3 rounded-md border border-gray-200 dark:border-gray-700 border-l-4 border-l-blue-500 bg-white dark:bg-gray-900/60 px-3 py-2 text-sm"
          >
            <.icon name="hero-key" class="w-4 h-4 text-blue-600 dark:text-blue-400 shrink-0" />
            <span class="text-gray-700 dark:text-gray-200">
              Auth profile match: <span class="font-medium">{@auth_profile_match.name}</span>
              <span class="text-xs text-gray-500 dark:text-gray-300">
                ({grant_type_label(@auth_profile_match.grant_type)})
              </span>
            </span>

            <.link
              :if={@can_manage_auth_profiles}
              id={@dom_prefix <> "replay-auth-manage-link"}
              navigate={~p"/tenants/#{@tenant_id}?tenants_tab=authorization"}
              class="text-xs text-blue-600 dark:text-blue-400 hover:underline shrink-0"
            >
              Manage
            </.link>

            <label class="ml-auto flex items-center gap-2 cursor-pointer">
              <input
                type="checkbox"
                id={@dom_prefix <> "replay-reauthorize"}
                name="reauthorize"
                value="true"
                checked={@reauthorize}
                class="alternera-check"
              />
              <span class="text-gray-600 dark:text-gray-300">
                Re-authorize before sending (replaces recorded Authorization header)
              </span>
            </label>
          </div>

          <%!-- No profile matches: point admins at the management page so
                     they discover host-bound auth exists (FR-023 discovery). --%>
          <div
            :if={!@auth_profile_match && @can_manage_auth_profiles}
            id={@dom_prefix <> "replay-auth-nomatch-link"}
            class="mt-3 flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-300"
          >
            <.icon name="hero-key" class="w-3.5 h-3.5 shrink-0" />
            <span>
              No authorization profile matches this host —
              <.link
                navigate={~p"/tenants/#{@tenant_id}?tenants_tab=authorization"}
                class="text-blue-600 dark:text-blue-400 hover:underline"
              >
                add one
              </.link>
              to auto-inject a fresh token on replay.
            </span>
          </div>

          <ReplayPrepared.pipeline_box
            :if={@prepare? && @request_mode == :prepared}
            id={"#{@id}-prepare"}
            pipelines={@pipelines}
            pipeline_id={@prepare_pipeline_id}
            steps={@pipeline_steps}
            gone={@prepare_gone}
          />

          <ReplayPrepared.redacted_list
            :if={@simulator? && @preview}
            id={"#{@id}-redacted"}
            fields={@preview.fields}
            reauthorize={@reauthorize && @auth_profile_match != nil}
          />

          <%!-- Tabs --%>
          <div class="mt-4 flex items-center gap-1 border-b border-gray-200 dark:border-gray-700 pb-2">
            <button
              type="button"
              phx-click="set_tab"
              phx-value-tab="params"
              phx-target={@myself}
              class={tab_class("params", @active_tab)}
            >
              Params
              <span :if={enabled_count(@params) > 0} class="ml-1 text-xs font-normal">
                {enabled_count(@params)}
              </span>
            </button>
            <button
              type="button"
              phx-click="set_tab"
              phx-value-tab="headers"
              phx-target={@myself}
              class={tab_class("headers", @active_tab)}
            >
              Headers
              <span :if={enabled_count(@headers) > 0} class="ml-1 text-xs font-normal">
                {enabled_count(@headers)}
              </span>
            </button>
            <button
              type="button"
              phx-click="set_tab"
              phx-value-tab="body"
              phx-target={@myself}
              class={tab_class("body", @active_tab)}
            >
              Body
              <span :if={@body_size > 0 || @body != ""} class="ml-1 text-xs font-normal">
                ●
              </span>
            </button>
          </div>

          <%!-- All panes stay in the DOM (hidden via CSS) so phx-change
                     always carries the full form state. --%>
          <div class={["mt-3", @active_tab != "params" && "hidden"]}>
            <.kv_rows
              rows={@params}
              field="params"
              id_prefix={"#{@id}-params"}
              remove_event="remove_param"
              key_placeholder="key"
              value_placeholder="value"
              myself={@myself}
              dom_prefix={@dom_prefix}
              peek_permitted={@masking_permitted}
              redacted_note={match?({kind, _} when kind in [:copy, :saved], @source)}
            />
            <button
              type="button"
              phx-click="add_param"
              phx-target={@myself}
              class="mt-2 inline-flex items-center text-sm text-blue-600 dark:text-blue-400 hover:underline"
            >
              <.icon name="hero-plus" class="w-4 h-4 mr-1" /> Add query param
            </button>
          </div>

          <div class={["mt-3", @active_tab != "headers" && "hidden"]}>
            <.kv_rows
              rows={@headers}
              field="headers"
              remove_event="remove_header"
              key_placeholder="Header-Name"
              value_placeholder="value"
              id_prefix={"#{@id}-headers"}
              name_suggestions={header_name_suggestions()}
              myself={@myself}
              dom_prefix={@dom_prefix}
              allow_override={true}
              peek_permitted={@masking_permitted}
              redacted_note={match?({kind, _} when kind in [:copy, :saved], @source)}
            />
            <button
              type="button"
              phx-click="add_header"
              phx-target={@myself}
              class="mt-2 inline-flex items-center text-sm text-blue-600 dark:text-blue-400 hover:underline"
            >
              <.icon name="hero-plus" class="w-4 h-4 mr-1" /> Add header
            </button>
            <p class="mt-2 text-xs text-gray-500 dark:text-gray-300">
              Content-Length and connection/framing headers are set
              automatically. Masked values are sent as recorded — use the
              <.icon name="hero-pencil-square" class="w-3.5 h-3.5 inline align-text-bottom" />
              button to override one with a fresh value (e.g. a current
              session cookie). Header order isn't recorded, so it may
              differ from the original request.
            </p>
          </div>

          <%!-- pl-1: inset the textarea slightly from the column's left
                     edge so its border/focus ring isn't flush against (and
                     clipped by) the scroll container. --%>
          <div class={["mt-3 pl-1", @active_tab != "body" && "hidden"]}>
            <.callout
              :if={body_unsendable(assigns)}
              id={@dom_prefix <> "replay-copy-body-callout"}
              kind={:warning}
              size={:sm}
              class="mb-2"
            >
              <:title>{body_problem_title(body_unsendable(assigns))}</:title>
              {body_problem_text(body_unsendable(assigns))}
              {if @body_lock,
                do: "Clear it to send no body.",
                else: "Edit it, or clear it to send no body."}
              <div class="mt-2">
                <button
                  type="button"
                  id={@dom_prefix <> "replay-copy-body-clear"}
                  phx-click="clear_copy_body"
                  phx-target={@myself}
                  class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                >
                  Clear body
                </button>
              </div>
            </.callout>

            <div
              :if={@body_truncated}
              class="mb-2 text-xs text-amber-700 dark:text-amber-400 flex items-center gap-1"
            >
              <.icon name="hero-exclamation-triangle" class="w-4 h-4" />
              The recorded body was truncated — the replay sends only the stored prefix.
            </div>

            <div
              :if={@body_decompressed && @body_lock == nil}
              id={@dom_prefix <> "replay-body-decompressed-note"}
              class="mb-2 text-xs text-gray-500 dark:text-gray-300 flex items-center gap-1"
            >
              <.icon name="hero-arrows-pointing-out" class="w-3.5 h-3.5" />
              Body shown decompressed — it is recompressed to match the
              content-encoding header when sent.
            </div>

            <div
              :if={@body_peeked}
              id={@dom_prefix <> "replay-body-peeked-note"}
              class="mb-2 text-xs text-gray-500 dark:text-gray-300 flex items-center gap-1"
            >
              The recorded body is shown, masked parts included.
              <MaskedValue.peek_button
                id={@dom_prefix <> "replay-peek-body"}
                ref="body"
                shown={true}
                target={@myself}
              />
            </div>

            <div :if={@body_lock == nil}>
              <div class="mb-2 flex justify-end">
                <EditorFind.editor_find
                  id={@dom_prefix <> "replay-body-find"}
                  target_id={@dom_prefix <> "replay-body"}
                  mode="textarea"
                  placeholder="Find in body"
                  input_class="w-44"
                />
              </div>
              <div class="relative">
                <textarea
                  id={@dom_prefix <> "replay-body"}
                  name="body"
                  rows="14"
                  spellcheck="false"
                  placeholder="Request body (empty = no body)"
                  class="alternera-input w-full font-mono text-sm"
                >{@body}</textarea>
                <EditorFind.find_mirror for={@dom_prefix <> "replay-body"} />
              </div>
            </div>
          </div>
        </form>

        <%!-- Locked (masked/binary/oversized) request body: rendered via the
                   shared exchange-view body pipeline, outside the form (its
                   download button would otherwise submit the form). --%>
        <div :if={@body_lock} class={["mt-3", @active_tab != "body" && "hidden"]}>
          <div class="mb-2 text-xs text-gray-500 dark:text-gray-300 flex items-center gap-1">
            <.icon name="hero-lock-closed" class="w-3.5 h-3.5" />
            {body_lock_message(@body_lock)}
            <MaskedValue.peek_button
              :if={@masking_permitted && @body_lock == :masked}
              id={@dom_prefix <> "replay-peek-body"}
              ref="body"
              shown={false}
              target={@myself}
            />
          </div>
          <.body_display
            :if={@exchange_record}
            record={@exchange_record}
            tenant_id={@tenant_id}
            body_type="probe"
            id={"#{@dom_prefix}replay-request-body-#{@exchange_record.id}"}
            body_id={"#{@dom_prefix}body-probe-#{@exchange_record.id}"}
            target={@myself}
            show_label={false}
          />
        </div>
      </div>

      <div
        id={"#{@id}-column-resize"}
        data-replay-resize="column"
        role="separator"
        aria-orientation="vertical"
        title="Drag to resize, double-click to reset"
        class="alternera-replay-resize"
      />

      <%!-- Response column --%>
      <%!-- Flex column so the body display can grow to the bottom of the
                 modal (`fill_height` on `.body_display` below); every level
                 down to the pre is a `flex flex-col min-h-0` chain. The
                 `ReplayLayout` hook folds and sizes the sections. --%>
      <div class="pl-4 h-full min-h-0 flex flex-col">
        <h3 class={[
          "font-semibold text-gray-900 dark:text-white border-b pb-2 mb-4",
          @simulator? && "flex items-center gap-2"
        ]}>
          <%= if shows_request?(assigns) do %>
            What will be sent
            <.alternera_badge id={"#{@id}-preview-pill"} color="gray">Preview</.alternera_badge>
          <% else %>
            Response
          <% end %>
          <button
            :if={@simulator? && !@sending && (@response || @response_error)}
            id={"#{@id}-swap"}
            type="button"
            phx-click={if(shows_request?(assigns), do: "show_response", else: "show_request")}
            phx-target={@myself}
            class="ml-auto text-xs font-normal text-blue-600 dark:text-blue-400 hover:underline"
          >
            {if shows_request?(assigns), do: "Back to the response", else: "What will be sent"}
          </button>
        </h3>

        <ReplayPrepared.preview_panel
          :if={shows_request?(assigns)}
          id={"#{@id}-preview"}
          mode={@request_mode}
          note={preview_note(assigns)}
          reauthorize={@reauthorize && @auth_profile_match != nil}
          preview={@preview}
          loading={@preview_running}
          target={@myself}
        />

        <.expected_panel
          :if={
            !shows_request?(assigns) && @example && @example[:expected] &&
              @example.expected.responses != []
          }
          id={"#{@id}-expected"}
          expected={@example.expected}
          checks={if(@response, do: @example_checks, else: [])}
        />

        <div
          :if={@response_error && !shows_request?(assigns)}
          class="text-sm text-red-600 dark:text-red-400"
        >
          {@response_error}
        </div>

        <.details_loading :if={@sending} message="Sending request..." />

        <div
          :if={!@simulator? && !@sending && !@response && !@response_error}
          class="flex flex-col items-center justify-center h-64 text-gray-600 dark:text-gray-300"
        >
          <%!-- Submits the request form from outside it (`form=`), as Send
               does, so the send is the same in every way. --%>
          <button
            type="submit"
            form={"#{@id}-form"}
            id={"#{@id}-send-placeholder"}
            disabled={@url == ""}
            class="alternera-icon-btn mb-2 p-2"
            aria-label="Send the request"
            title="Send the request"
          >
            <.icon name="hero-paper-airplane" class="w-8 h-8" />
          </button>
          <p class="text-sm">Send the request to see the response here</p>
        </div>

        <div :if={@response && !shows_request?(assigns)} class="gap-4 flex-1 min-h-0 flex flex-col">
          <div class="flex flex-wrap items-center gap-3 text-sm shrink-0">
            <.status_badge status_code={@response.status} />
            <span class="text-gray-500 dark:text-gray-300">
              {format_us(@response.time_us)}
            </span>
            <span class="text-gray-500 dark:text-gray-300">
              {AlterneraWeb.CoreComponents.format_bytes(byte_size(@response.body))}
            </span>
            <span :if={@replay_summary} class="text-xs text-gray-600 dark:text-gray-300">
              {replay_summary_label(@replay_summary)}
            </span>
            <.alternera_button
              :if={@sent_request}
              id={"#{@id}-save-as-example"}
              type="button"
              variant="outline"
              size="xs"
              phx-click="save_as_example"
              phx-target={@myself}
              class="ml-auto"
              title="Open a new example of the operation this request is for, filled in from it"
            >
              <.icon name="hero-bookmark" class="h-3.5 w-3.5" /> Save as example
            </.alternera_button>
          </div>
          <p
            :if={@save_example_error}
            id={"#{@id}-save-as-example-error"}
            class="text-xs text-orange-700 dark:text-orange-300"
          >
            {@save_example_error}
          </p>

          <%!-- `alternera-replay-sections` shares the column out by weight. A
               handle comes before a section, and the hook shows the ones
               between two open sections. --%>
          <div class="alternera-replay-sections">
            <section
              :if={map_size(@response_headers) > 0}
              id={@dom_prefix <> "replay-section-headers"}
              data-replay-section="headers"
              class="alternera-replay-section"
            >
              <.details_kv_list
                items={@response_headers}
                id={"#{@dom_prefix}replay-response-headers-#{@exchange_id}"}
                label="Headers"
                collapsible
                max_height=""
                show_filter_buttons={false}
                value_class_fn={&masked_value_class/1}
                peek={response_peek(assigns, @myself)}
                peek_ref="resp_header"
              />
            </section>

            <.section_resize :if={@response_record} />
            <section
              :if={@response_record}
              id={@dom_prefix <> "replay-section-body"}
              data-replay-section="body"
              data-replay-response-body
              class="alternera-replay-section"
            >
              <.body_display
                record={@response_record}
                tenant_id={@tenant_id}
                peek={response_peek(assigns, @myself)}
                peek_ref="resp_body"
                body_type="response"
                id={"#{@dom_prefix}replay-response-body-#{@response_record.id}"}
                body_id={response_body_id(assigns)}
                target={@myself}
                collapsible
                fill_height
              />
              <%!-- Only claim what is always true: whether the full body is
                         available anywhere depends on the send mode, the record
                         toggle, and the recording pipeline's own truncation. --%>
              <p
                :if={@response_record.preview_truncated}
                data-fold-note
                class="mt-1 shrink-0 text-xs text-gray-500 dark:text-gray-300"
              >
                Preview truncated — showing the first {AlterneraWeb.CoreComponents.format_bytes(
                  byte_size(@response_record.response_text_body)
                )} of {AlterneraWeb.CoreComponents.format_bytes(@response_record.response_body_size)}.
              </p>
            </section>

            <div
              :if={!@response_record}
              class="shrink-0 text-xs text-gray-500 dark:text-gray-300 italic"
            >
              No body content
            </div>

            <.section_resize :if={@pipeline && match?({:ran, _}, @run)} />
            <.run_panel
              :if={@pipeline && @run}
              run={@run}
              pipeline={@pipeline}
              marks={Map.take(@replay_summary || %{}, [:served, :drafted])}
              current_user={assigns[:current_user]}
              myself={@myself}
              dom_prefix={@dom_prefix}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp section_resize(assigns) do
    ~H"""
    <div
      data-replay-resize="section"
      role="separator"
      aria-orientation="horizontal"
      title="Drag to resize, double-click to reset"
      class="alternera-replay-resize"
    />
    """
  end

  @doc """
  What the pipeline did with the replay, under the response's body: looking,
  ran (its steps, masked as the Executions views mask them), did not run, or
  no run found yet.
  """
  attr :run, :any, required: true
  attr :pipeline, :map, required: true
  attr :current_user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: ""

  attr :marks, :map,
    default: %{},
    doc:
      "the words for a pipeline that ran as it is served and as a draft (`:served`, `:drafted`)"

  def run_panel(%{run: :looking} = assigns) do
    ~H"""
    <p
      id={@dom_prefix <> "replay-run-looking"}
      class="shrink-0 text-sm text-gray-500 dark:text-gray-300"
    >
      Looking for the run…
    </p>
    """
  end

  def run_panel(%{run: {:ran, %{execution: execution, others: others}}} = assigns) do
    assigns = assign(assigns, execution: execution, ran: RanPipelines.tree([execution | others]))

    ~H"""
    <section
      id={@dom_prefix <> "replay-run-ran"}
      data-replay-section="run"
      data-collapsed
      class="alternera-replay-section alternera-card p-3 gap-2 [&_h2]:text-sm"
    >
      <%!-- Outside the scrolling steps, so Show on the flow stays in view,
           folded as well. --%>
      <div class="flex flex-wrap items-center gap-2 text-sm shrink-0">
        <.section_toggle
          title="Pipeline"
          open={false}
          class="font-semibold text-gray-900 dark:text-white"
        />
        <.alternera_badge
          id={@dom_prefix <> "replay-run-outcome"}
          color={if @execution.success, do: "sky", else: "orange"}
        >
          {if @execution.success, do: "ok", else: "failed"}
        </.alternera_badge>
        <span class="text-xs tabular-nums text-gray-500 dark:text-gray-300">
          {run_details(@execution, @current_user)}
        </span>
        <button
          id={@dom_prefix <> "replay-run-show"}
          type="button"
          phx-click="show_run"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs ml-auto"
        >
          Show on the flow
        </button>
      </div>
      <div
        :if={RanPipelines.count(@ran) > 1}
        id={@dom_prefix <> "replay-run-pipelines"}
        class="max-h-48 shrink-0 overflow-y-auto text-xs"
      >
        <h3 class="mb-1 font-medium text-gray-700 dark:text-gray-200">Pipelines that ran</h3>
        <.ran_pipelines ran={@ran} marks={@marks} />
      </div>
      <div id={@dom_prefix <> "replay-run-steps"} data-fold-body class="space-y-2">
        <PipelineExecutionComponents.steps_section execution={@execution} />
      </div>
    </section>
    """
  end

  def run_panel(%{run: {:not_run, %{others: others}}} = assigns) do
    assigns = assign(assigns, :others, others)

    ~H"""
    <section id={@dom_prefix <> "replay-run-not-run"} class="alternera-card p-3 text-sm shrink-0">
      <p class="font-semibold text-gray-900 dark:text-white">
        {@pipeline.name} did not run on this request
      </p>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        An edited path or host can stop it matching.
        <span :if={@others != []}>Ran instead: {other_names(@others)}.</span>
      </p>
    </section>
    """
  end

  def run_panel(%{run: :not_found} = assigns) do
    ~H"""
    <section id={@dom_prefix <> "replay-run-not-found"} class="alternera-card p-3 text-sm shrink-0">
      <p class="font-semibold text-gray-900 dark:text-white">The run was not found yet</p>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        It can take a moment to be recorded; the tenant may not record this request.
        <.link
          id={@dom_prefix <> "replay-run-executions"}
          navigate={FlowComponents.flow_path(@pipeline.id, nil, tab: :executions)}
          data-workbench-open={FlowComponents.workbench_key(@pipeline.id, nil, tab: :executions)}
          class="text-blue-600 dark:text-blue-400 hover:underline"
        >
          The pipeline's Executions
        </.link>
      </p>
    </section>
    """
  end

  def run_panel(%{run: nil} = assigns), do: ~H""

  attr :ran, :list, required: true
  attr :marks, :map, required: true
  attr :nested?, :boolean, default: false

  # Each pipeline over those it called.
  defp ran_pipelines(assigns) do
    ~H"""
    <ul class={[
      "space-y-1",
      @nested? && "mt-1 ml-1.5 border-l border-gray-200 pl-3 dark:border-gray-700"
    ]}>
      <li :for={pipeline <- @ran} data-ran-pipeline={pipeline.id}>
        <div class="flex items-center gap-2">
          <span class="min-w-0 truncate text-gray-900 dark:text-white" title={pipeline.name}>
            {pipeline.name}
          </span>
          <.alternera_badge color={if(pipeline.draft?, do: "indigo", else: "gray")} class="shrink-0">
            {if pipeline.draft?, do: @marks[:drafted] || "Draft", else: @marks[:served] || "Live"}
          </.alternera_badge>
        </div>
        <.ran_pipelines :if={pipeline.called != []} ran={pipeline.called} marks={@marks} nested? />
      </li>
    </ul>
    """
  end

  attr :rows, :list, required: true
  attr :field, :string, required: true
  attr :remove_event, :string, required: true
  attr :key_placeholder, :string, required: true
  attr :value_placeholder, :string, required: true
  attr :myself, :any, required: true
  attr :allow_override, :boolean, default: false
  attr :redacted_note, :boolean, default: false
  attr :peek_permitted, :boolean, default: false
  attr :id_prefix, :string, required: true
  attr :dom_prefix, :string, default: ""
  attr :name_suggestions, :list, default: []

  defp kv_rows(assigns) do
    ~H"""
    <div class="space-y-1.5">
      <p :if={@rows == []} class="text-sm text-gray-500 dark:text-gray-300 italic">
        None
      </p>
      <%= for {row, index} <- Enum.with_index(@rows) do %>
        <div class="flex items-center gap-2">
          <input
            type="checkbox"
            name={"#{@field}[#{index}][enabled]"}
            value="true"
            checked={row.enabled}
            class="alternera-check"
          />
          <%!-- Masked rows: disabled inputs (not submitted), key shown, value
             rendered as the mask token — the real value stays server-side and
             is sent as recorded on replay. --%>
          <.suggest_input
            :if={!row.masked}
            id={"#{@id_prefix}-#{index}-key"}
            name={"#{@field}[#{index}][key]"}
            value={row.key}
            suggestions={@name_suggestions}
            placeholder={@key_placeholder}
            spellcheck="false"
            class={[input_class(), "w-full font-mono"]}
            wrapper_class="w-1/3"
          />
          <input
            :if={row.masked}
            type="text"
            value={row.key}
            disabled
            class={[input_class(), "w-1/3 font-mono opacity-60 cursor-not-allowed"]}
          />
          <input
            :if={!row.masked}
            type="text"
            name={"#{@field}[#{index}][value]"}
            value={row.value}
            placeholder={@value_placeholder}
            autocomplete="off"
            spellcheck="false"
            class={[input_class(), "flex-1 min-w-0 font-mono"]}
          />
          <%!-- Masked value: read-only mask token by default; when overridden,
             an editable input the user can paste a fresh value into. The
             recorded value never reaches the browser in either case. --%>
          <input
            :if={row.masked && !Map.get(row, :override, false)}
            type="text"
            value={mask_token()}
            disabled
            title="Masked value — the replay sends the recorded value"
            class={[
              input_class(),
              "flex-1 min-w-0 font-mono text-red-600 dark:text-red-400 cursor-not-allowed"
            ]}
          />
          <input
            :if={row.masked && Map.get(row, :override, false)}
            type="text"
            name={"#{@field}[#{index}][value]"}
            value={Map.get(row, :override_value, "")}
            placeholder="Enter a new value (recorded value hidden)"
            autocomplete="off"
            spellcheck="false"
            class={[input_class(), "flex-1 min-w-0 font-mono"]}
          />
          <%!-- Override toggle for masked rows (headers only). --%>
          <button
            :if={@allow_override && row.masked}
            type="button"
            phx-click="toggle_override"
            phx-value-index={index}
            phx-target={@myself}
            class={[
              "p-1.5",
              if(Map.get(row, :override, false),
                do: "text-blue-600 dark:text-blue-400 hover:text-blue-800",
                else: "text-gray-400 hover:text-blue-600 dark:hover:text-blue-400"
              )
            ]}
            title={
              if(Map.get(row, :override, false),
                do: "Discard override — send the recorded value",
                else: "Override — send a new value instead of the recorded one"
              )
            }
          >
            <.icon
              name={
                if(Map.get(row, :override, false),
                  do: "hero-arrow-uturn-left",
                  else: "hero-pencil-square"
                )
              }
              class="w-4 h-4"
            />
          </button>
          <%!-- Peek, for a viewer who may look at masked values: the row
             becomes an ordinary editable one, and masked again. --%>
          <MaskedValue.peek_button
            :if={@peek_permitted && (row.masked || peeked?(row))}
            id={"#{@dom_prefix}replay-peek-#{@field}-#{index}"}
            ref={"#{@field}:#{index}"}
            shown={peeked?(row)}
            target={@myself}
            class="!p-1.5"
          />
          <button
            type="button"
            phx-click={@remove_event}
            phx-value-index={index}
            phx-target={@myself}
            class="p-1.5 text-gray-400 hover:text-red-600 dark:hover:text-red-400"
            title="Remove"
          >
            <.icon name="hero-trash" class="w-4 h-4" />
          </button>
        </div>
        <p
          :if={@redacted_note and redacted?(row)}
          id={"#{@id_prefix}-#{index}-redacted"}
          class="pl-6 text-xs text-gray-500 dark:text-gray-300"
        >
          Redacted in the stored copy, so unchecked: type a value to send it.
        </p>
      <% end %>
    </div>
    """
  end
end
