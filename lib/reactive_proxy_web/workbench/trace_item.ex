defmodule ReactiveProxyWeb.Workbench.TraceItem do
  @moduledoc """
  The trace as a Workbench item (`ReactiveProxyWeb.Workbench.Item`), keyed
  `"trace:<exchange id>"`: what the monitor's trace modal shows (feature
  054), in a tab.

  The tab's state is the modal map of `ReactiveProxyWeb.Live.Shared.TraceMembers`,
  read once when the tab opens (the exchange as the user in the tab's
  tenant, its trace counted, its members read) and kept while the tab is
  open, members already opened included, so switching back to the tab reads
  nothing.

  The component draws `HttpExchangeComponents.trace_modal_body/1` with the
  attrs the HTTP tab passes, computed here for the tab's user and tenant as
  the monitor computes them: the masking lists, the peek permission
  (`MaskingReveal`), the test and pipeline write roles. What the monitor's
  modal does to the table, the Workbench does to the page behind it: a
  member's Open and "Show all N in the table" move it to `/monitor` with
  that filter. The row menu's Create test opens the test editor as a tab
  after this one (`Workbench.TestEditorItem`), and Create pipeline the
  pipeline editor (`Workbench.PipelineEditorItem`). What would
  act on a monitor tab that may not be there (ignore a host, file storage,
  extract a certificate) is left out.

  A member's Pipelines group keeps its Show (`pipeline_executions_show`),
  which the monitor's modal hides: here it opens the member's pipeline
  executions as a tab after this one, as a member's test execution Show
  does (both are `data-workbench-open` links the hook catches; a click it
  did not catch arrives here as `show_pipeline_executions`).

  Peeked values live in this component and go with it: switching tabs draws
  every value masked again.
  """

  use ReactiveProxyWeb, :live_component

  @behaviour ReactiveProxyWeb.Workbench.Item

  require Logger

  import ReactiveProxyWeb.Components.HttpExchangeComponents, only: [trace_modal_body: 1]
  import ReactiveProxyWeb.NotificationHelpers

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Proxy.TraceContext
  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.Components.BlockedAddressNote
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxyWeb.Live.Shared.BodyDownload
  alias ReactiveProxyWeb.Live.Shared.MaskingReveal
  alias ReactiveProxyWeb.Live.Shared.TraceMembers
  alias ReactiveProxyWeb.PipelineWriteAccess
  alias ReactiveProxyWeb.TestWriteAccess
  alias ReactiveProxyWeb.Workbench
  alias ReactiveProxyWeb.Workbench.PipelineEditorItem
  alias ReactiveProxyWeb.Workbench.TestEditorItem

  @log "Workbench.TraceItem"

  # ---- Item ----------------------------------------------------------------

  @impl ReactiveProxyWeb.Workbench.Item
  def type, do: "trace"

  @impl ReactiveProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl ReactiveProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case TraceMembers.open(user, tenant_id, id) do
      {:ok, modal} -> {:ok, modal}
      {:refused, reason} -> {:error, refusal(reason, tenant_id)}
    end
  end

  @impl ReactiveProxyWeb.Workbench.Item
  def title(%{trace_hex: hex}), do: "Trace · " <> String.slice(hex, 0, 8) <> "…"

  defp refusal(:error, _tenant_id), do: "not an exchange id"

  defp refusal({:error, error}, tenant_id),
    do: "not readable in tenant #{tenant_id} (#{inspect(error)})"

  defp refusal(count, _tenant_id) when is_integer(count), do: "the exchange is alone in its trace"

  @doc """
  The buttons the Workbench floats in its frame's corner for this tab:
  "Show all N in the table" for a trace over the members limit. `target` is
  the item component's element.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true

  @impl ReactiveProxyWeb.Workbench.Item
  def actions(assigns) do
    ~H"""
    <button
      :if={Map.get(@state, :more?, false)}
      type="button"
      id="workbench-trace-show-all"
      phx-click="show_trace"
      phx-value-trace={@state.trace_hex}
      phx-target={@target}
      class="rp-btn rp-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-funnel" class="w-4 h-4 mr-1.5" /> Show all {@state.count} in the table
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns
    first? = not Map.has_key?(socket.assigns, :modal)

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:modal, tab.state)
      |> assign(:current_user, user)
      |> assign(:tenant_id, tab.tenant_id)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:return_to, assigns[:return_to] || ~p"/monitor")

    {:ok, if(first?, do: assign_context(socket, user, tab.tenant_id), else: socket)}
  end

  # What the monitor reads at mount for its tenant, for this tab's tenant:
  # the masking lists and the peek permission, the write roles, the probes
  # flag and whether the viewer runs the installation. Read once per
  # mount, as the monitor does; the create events read the roles again.
  defp assign_context(socket, user, tenant_id) do
    socket
    |> MaskingReveal.assign_masking(user, tenant_id)
    |> assign(:mask_headers, Settings.get_mask_headers(tenant_id))
    |> assign(:mask_query_params, Settings.get_mask_query_params(tenant_id))
    |> assign(
      :can_create_test,
      TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id))
    )
    |> assign(
      :can_create_pipeline,
      PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id))
    )
    |> assign(:probes_enabled, ReactiveProxy.Features.probes_enabled?())
    |> assign(:operator, BlockedAddressNote.operator?(user))
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={ReactiveProxyWeb.Workbench.item_dom_id(@key)} data-workbench-item={@key}>
      <.trace_modal_body
        modal={@modal}
        timezone={@timezone}
        target={@myself}
        detail_attrs={
          %{
            masking_enabled: @masking_enabled,
            mask_headers: @mask_headers,
            mask_query_params: @mask_query_params,
            peek: if(@masking_permitted, do: %{target: @myself, values: @peeked}),
            tenant_id: @tenant_id,
            return_to: @return_to,
            probes_enabled: @probes_enabled,
            can_create_test: @can_create_test,
            can_create_pipeline: @can_create_pipeline,
            operator: @operator,
            pipeline_executions_show: true
          }
        }
      />
    </div>
    """
  end

  # A member's line: its details open under it, or close again. The first
  # opening reads the member (`TraceMembers.expand/4`); the state goes back
  # to the Workbench so the tab keeps it.
  @impl Phoenix.LiveComponent
  def handle_event("toggle_trace_member", %{"id" => id}, socket) do
    %{modal: modal} = socket.assigns

    if TraceMembers.member?(modal, id) do
      socket =
        if TraceMembers.expanded?(modal, id) do
          socket
          |> MaskingReveal.forget_row(id)
          |> put_modal(TraceMembers.collapse(modal, id))
        else
          reader = {socket.assigns.current_user, socket.assigns.tenant_id}
          put_modal(socket, TraceMembers.expand(modal, id, reader, @log))
        end

      {:noreply, socket}
    else
      Logger.warning(
        "[#{@log}] toggle_trace_member for #{inspect(id)}, which is not a member of " <>
          "trace #{inspect(modal[:trace_hex])}; ignored"
      )

      {:noreply, socket}
    end
  end

  # A member's Open: the page behind becomes the monitor's HTTP tab with
  # that exchange as its only row (the ID filter), expanded, as the
  # monitor's own Open does to its table. The Workbench stays open.
  def handle_event("show_parent_exchange", %{"id" => id}, socket) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        href = monitor_href(socket, %{"id" => id, "http_expanded" => id})
        {:noreply, Workbench.navigate(socket, href, false)}

      :error ->
        Logger.warning("[#{@log}] show_parent_exchange with a malformed id: #{inspect(id)}")
        {:noreply, socket}
    end
  end

  # "Show all N in the table": the page behind becomes the monitor's HTTP
  # tab filtered to the trace, under its "Trace" chip.
  def handle_event("show_trace", %{"trace" => trace}, socket) do
    case TraceContext.from_input(trace) do
      {:ok, trace_id} ->
        href = monitor_href(socket, %{"trace_id" => TraceContext.to_hex(trace_id)})
        {:noreply, Workbench.navigate(socket, href, false)}

      :error ->
        Logger.warning("[#{@log}] show_trace with a malformed trace: #{inspect(trace)}")
        {:noreply, socket}
    end
  end

  # A member's Pipeline Executions Show that the hook did not catch: a tab
  # of their own, after this one, in this tab's tenant.
  def handle_event("show_pipeline_executions", %{"exchange-id" => id}, socket) do
    if TraceMembers.member?(socket.assigns.modal, id) do
      send(self(), {:workbench_open, "pipeline-executions:" <> id, socket.assigns.tenant_id})
    else
      Logger.warning(
        "[#{@log}] show_pipeline_executions for #{inspect(id)}, which is not a member of " <>
          "trace #{inspect(socket.assigns.modal[:trace_hex])}; ignored"
      )
    end

    {:noreply, socket}
  end

  # The row menu's create items open the test editor on a test seeded from
  # the member, as a tab after this one. The role is read again, as the HTTP
  # tab reads it.
  def handle_event("create_mock", %{"request_id" => id}, socket),
    do: {:noreply, open_test_editor(socket, "create_mock", id, :mock)}

  def handle_event("create_assertion", %{"request_id" => id}, socket),
    do: {:noreply, open_test_editor(socket, "create_assertion", id, :spy)}

  def handle_event("create_probe", %{"request_id" => id}, socket) do
    if ReactiveProxy.Features.probes_enabled?() do
      {:noreply, open_test_editor(socket, "create_probe", id, :probe)}
    else
      Logger.warning("[#{@log}] Refused create_probe: probes feature is disabled")
      {:noreply, notify_error(socket, "Probes are not enabled")}
    end
  end

  # Create pipeline: the pipeline editor on a pipeline seeded from the
  # member, as a tab after this one. The role is read again, as the HTTP tab
  # reads it.
  def handle_event("create_pipeline", %{"request_id" => id}, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        key = PipelineEditorItem.new_key(%{"from_exchange" => id})
        send(self(), {:workbench_open, key, tenant_id})
        {:noreply, socket}

      access ->
        PipelineWriteAccess.log_refusal("#{@log} create_pipeline", user, tenant_id, access)

        {:noreply,
         notify_error(socket, PipelineWriteAccess.refusal_message(access, "create pipelines"))}
    end
  end

  # The peek button beside a masked value (`MaskingReveal.peek/3` reads the
  # permission again), and hiding the value again. Both change the value in
  # place; a value that cannot be masked again in place is drawn again,
  # which here is a render of this component.
  def handle_event("reveal_masked_value", %{"row" => ref}, socket) do
    case MaskingReveal.peek(socket, ref, @log) do
      {:ok, socket, _ref} -> {:noreply, socket}
      {:error, socket, message} -> {:noreply, notify_error(socket, message)}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket) do
    case MaskingReveal.hide(socket, ref, @log) do
      {:redraw, socket, _ref} -> {:noreply, socket}
      {socket, _ref} -> {:noreply, socket}
    end
  end

  # A file-stored body's Download, as on the monitor.
  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case BodyDownload.prepare(record_id, type, user, tenant_id) do
      {:ok, payload} -> {:noreply, push_event(socket, "download", payload)}
      {:error, message} -> {:noreply, notify_error(socket, message)}
      :ignore -> {:noreply, socket}
    end
  end

  # A body's Raw, Prettify and Expand nested (the `BodyDisplay` hook). The
  # monitor reads the exchange again; here it is the member already read
  # into the tab, masked or as stored as the viewer is peeking at it.
  def handle_event("show_raw_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]

    payload =
      case body_content(socket, params) do
        {:ok, :text, content} ->
          %{"body_id" => body_id, "is_prettified" => false, "content" => content}

        _other ->
          %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("prettify_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]

    payload =
      case body_content(socket, params) do
        {:ok, :text, text} ->
          %{"body_id" => body_id, "is_prettified" => true, "has_nested" => nested_json?(text)}

        _other ->
          %{"body_id" => body_id, "is_prettified" => true}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("expand_nested_json", params, socket) do
    body_id = params["body_id"] || params["body-id"]

    with {:ok, :text, text} <- body_content(socket, params),
         {:ok, expanded} <- JsonFormatter.prettify_json_with_nested(text, true) do
      {:noreply,
       push_event(socket, "update_body_display", %{
         "body_id" => body_id,
         "content" => expanded,
         "is_expanded" => true,
         "is_prettified" => true
       })}
    else
      other ->
        Logger.warning("[#{@log}] Could not expand nested JSON of #{body_id}: #{inspect(other)}")
        {:noreply, notify_error(socket, "Failed to expand nested JSON")}
    end
  end

  def handle_event("collapse_nested_json", params, socket) do
    body_id = params["body_id"] || params["body-id"]

    {:noreply,
     push_event(socket, "update_body_display", %{"body_id" => body_id, "is_collapsed" => true})}
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's trace " <>
        "does not offer it"
    )

    {:noreply, socket}
  end

  defp put_modal(socket, modal) do
    send(self(), {:workbench_item_state, socket.assigns.key, modal})
    assign(socket, :modal, modal)
  end

  defp open_test_editor(socket, event, id, test_type) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        open_new_test(socket, test_type, id)

      access ->
        TestWriteAccess.log_refusal("#{@log} #{event}", user, tenant_id, access)
        notify_error(socket, TestWriteAccess.refusal_message(access, "create tests"))
    end
  end

  # The test editor on a test seeded from exchange `id`, as a tab after
  # this one (`Workbench.TestEditorItem`), in this tab's tenant.
  defp open_new_test(socket, test_type, id) do
    case TestEditorItem.new_key(%{"type" => to_string(test_type), "from_exchange" => id}) do
      {:ok, key} ->
        send(self(), {:workbench_open, key, socket.assigns.tenant_id})
        socket

      {:error, message} ->
        Logger.warning("[#{@log}] Refused a new test from exchange #{id}: #{message}")
        notify_error(socket, message)
    end
  end

  # The monitor's HTTP tab with `filters`, in the tab's tenant.
  defp monitor_href(socket, filters) do
    params =
      filters
      |> Map.put("monitor_tab", "http")
      |> then(fn p ->
        if socket.assigns.tenant_id,
          do: Map.put(p, "tenant_id", socket.assigns.tenant_id),
          else: p
      end)

    "/monitor?" <> URI.encode_query(params)
  end

  # The text of a member's body as the details show it: the body id names
  # the side ("probe" is the request), the record id the member.
  defp body_content(socket, params) do
    body_id = params["body_id"] || params["body-id"] || ""
    record_id = params["record_id"] || params["record-id"]
    body_type = if String.contains?(body_id, "response"), do: "response", else: "probe"

    case Map.get(socket.assigns.modal[:details] || %{}, record_id) do
      %{} = exchange ->
        field = if body_type == "response", do: "response_body", else: "request_body"
        scope = MaskingReveal.body_scope(socket.assigns, "http", record_id, field)
        DataMasker.get_displayable_body_content(exchange, scope, body_type)

      _not_open ->
        {:error, :not_an_open_member}
    end
  end

  defp nested_json?(text) do
    case Jason.decode(text) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _not_json -> false
    end
  end
end
