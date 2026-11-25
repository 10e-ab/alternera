defmodule AlterneraProxyWeb.Workbench.ExchangeDetails do
  @moduledoc """
  An exchange's details (`HttpExchangeComponents.http_exchange_details/1`)
  inside a Workbench item, for the two items that draw them: the trace's
  open members (`Workbench.TraceItem`) and the exchange viewer
  (`Workbench.ExchangeItem`).

  The item's component reads `assign_context/3` once when it mounts (what
  the monitor reads at mount for its tenant, for the tab's tenant), passes
  `detail_attrs/1` to the details and hands the events the details send to
  `handle_event/4`: peeking at a masked value (`MaskingReveal`), a body's
  Download, Raw, Prettify and nested JSON, and the row menu's Create test
  and Create pipeline, which open the editor as a tab after the item's,
  and Save as pipeline test (`SavePipelineTest`), whose owner dialog the
  item draws with `owner_choice/1`.
  What acts on a monitor tab that may not be there (ignore a host, file
  storage, extract a certificate) is not offered by the details here and
  not handled.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]
  import AlterneraProxyWeb.NotificationHelpers

  require Logger

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Settings
  alias AlterneraProxyWeb.Components.BlockedAddressNote
  alias AlterneraProxyWeb.Components.SaveAsExample
  alias AlterneraProxyWeb.Components.SavePipelineTest
  alias AlterneraProxyWeb.JsonFormatter
  alias AlterneraProxyWeb.Live.Shared.BodyDownload
  alias AlterneraProxyWeb.Live.Shared.MaskingReveal
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.TestWriteAccess
  alias AlterneraProxyWeb.Workbench.TestEditorItem

  @typedoc """
  What `handle_event/4` needs of the item: its log prefix and the exchange
  of a record id as the details show it (nil when the item has not read it).
  """
  @type opts :: %{log: String.t(), exchange: (String.t() | nil -> map() | nil)}

  @doc """
  What the monitor reads at mount for its tenant, for the tab's tenant: the
  masking lists and the peek permission, the write roles, the probes flag
  and whether the viewer runs the installation. Read once per mount of the
  item's component, as the monitor does; the create events read the roles
  again.
  """
  @spec assign_context(Phoenix.LiveView.Socket.t(), term(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def assign_context(socket, user, tenant_id) do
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
    |> assign(:probes_enabled, AlterneraProxy.Features.probes_enabled?())
    |> assign(:operator, BlockedAddressNote.operator?(user))
    |> assign(SavePipelineTest.assign_name(), nil)
  end

  @doc """
  Save as pipeline test's owner dialog, for the item's render (`assigns`
  with `myself`): open while the exchange ran several pipelines and none
  is picked yet.
  """
  @spec owner_choice(map()) :: Phoenix.LiveView.Rendered.t()
  def owner_choice(assigns) do
    SavePipelineTest.owner_choice_modal(%{
      choice: Map.get(assigns, SavePipelineTest.assign_name()),
      target: assigns.myself
    })
  end

  @doc """
  The attrs for `http_exchange_details/1` from the component's assigns
  (`assign_context/3`, plus `myself`, `tenant_id` and `return_to`), as the
  monitor's table passes them; the Pipelines group's Show and All steps are
  on, since here they open a tab rather than a modal of the page's.
  """
  @spec detail_attrs(map()) :: map()
  def detail_attrs(assigns) do
    %{
      masking_enabled: assigns.masking_enabled,
      mask_headers: assigns.mask_headers,
      mask_query_params: assigns.mask_query_params,
      peek: if(assigns.masking_permitted, do: %{target: assigns.myself, values: assigns.peeked}),
      tenant_id: assigns.tenant_id,
      return_to: assigns.return_to,
      probes_enabled: assigns.probes_enabled,
      can_create_test: assigns.can_create_test,
      can_create_pipeline: assigns.can_create_pipeline,
      operator: assigns.operator,
      pipeline_executions_show: true
    }
  end

  @doc """
  An event the details send: `{:noreply, socket}`, or `:unhandled` for one
  that is not theirs (the item handles or refuses it).
  """
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t(), opts()) ::
          {:noreply, Phoenix.LiveView.Socket.t()} | :unhandled
  def handle_event(event, params, socket, opts)

  # The row menu's create items open the test editor on a test seeded from
  # the exchange, as a tab after this one. The role is read again, as the
  # HTTP tab reads it.
  def handle_event("create_mock", %{"request_id" => id}, socket, %{log: log}),
    do: {:noreply, open_test_editor(socket, "create_mock", id, :mock, log)}

  def handle_event("create_assertion", %{"request_id" => id}, socket, %{log: log}),
    do: {:noreply, open_test_editor(socket, "create_assertion", id, :spy, log)}

  def handle_event("create_probe", %{"request_id" => id}, socket, %{log: log}) do
    if AlterneraProxy.Features.probes_enabled?() do
      {:noreply, open_test_editor(socket, "create_probe", id, :probe, log)}
    else
      Logger.warning("[#{log}] Refused create_probe: probes feature is disabled")
      {:noreply, notify_error(socket, "Probes are not enabled")}
    end
  end

  # Create pipeline: a new pipeline's flow seeded from the exchange, as a
  # tab after this one. The role is read again, as the HTTP
  # tab reads it.
  def handle_event("create_pipeline", %{"request_id" => id}, socket, %{log: log}) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        key = FlowComponents.new_workbench_key(%{"from_exchange" => id})
        send(self(), {:workbench_open, key, tenant_id})
        {:noreply, socket}

      access ->
        PipelineWriteAccess.log_refusal("#{log} create_pipeline", user, tenant_id, access)

        {:noreply,
         notify_error(socket, PipelineWriteAccess.refusal_message(access, "create pipelines"))}
    end
  end

  # Save as example: a new example of the operation the exchange is for,
  # as a tab after this one (`SaveAsExample`).
  def handle_event("save_as_example", %{"request_id" => id}, socket, %{log: log}) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    {:noreply, SaveAsExample.start(socket, id, user, tenant_id, log)}
  end

  # Save as pipeline test: saved at once when one pipeline ran on the
  # exchange, else the owner dialog opens (`owner_choice/1`), as on the
  # monitor's HTTP tab.
  def handle_event("create_pipeline_test", %{"request_id" => id}, socket, %{log: log}) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    {:noreply, SavePipelineTest.start(socket, id, user, tenant_id, log)}
  end

  def handle_event("save_pipeline_test_owner", params, socket, %{log: log}) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    {:noreply, SavePipelineTest.choose(socket, params, user, tenant_id, log)}
  end

  def handle_event("cancel_pipeline_test_owner", _params, socket, _opts),
    do: {:noreply, SavePipelineTest.cancel(socket)}

  # The peek button beside a masked value (`MaskingReveal.peek/3` reads the
  # permission again), and hiding the value again. Both change the value in
  # place; a value that cannot be masked again in place is drawn again,
  # which here is a render of the item's component.
  def handle_event("reveal_masked_value", %{"row" => ref}, socket, %{log: log}) do
    case MaskingReveal.peek(socket, ref, log) do
      {:ok, socket, _ref} -> {:noreply, socket}
      {:error, socket, message} -> {:noreply, notify_error(socket, message)}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket, %{log: log}) do
    case MaskingReveal.hide(socket, ref, log) do
      {:redraw, socket, _ref} -> {:noreply, socket}
      {socket, _ref} -> {:noreply, socket}
    end
  end

  # A file-stored body's Download, as on the monitor.
  def handle_event(
        "download_body",
        %{"record-id" => record_id, "type" => type},
        socket,
        _opts
      ) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case BodyDownload.prepare(record_id, type, user, tenant_id) do
      {:ok, payload} -> {:noreply, push_event(socket, "download", payload)}
      {:error, message} -> {:noreply, notify_error(socket, message)}
      :ignore -> {:noreply, socket}
    end
  end

  # A body's Raw, Prettify and Expand nested (the `BodyDisplay` hook). The
  # monitor reads the exchange again; here it is the exchange already read
  # into the tab, masked or as stored as the viewer is peeking at it.
  def handle_event("show_raw_body", params, socket, opts) do
    body_id = params["body_id"] || params["body-id"]

    payload =
      case body_content(socket, params, opts) do
        {:ok, :text, content} ->
          %{"body_id" => body_id, "is_prettified" => false, "content" => content}

        _other ->
          %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("prettify_body", params, socket, opts) do
    body_id = params["body_id"] || params["body-id"]

    payload =
      case body_content(socket, params, opts) do
        {:ok, :text, text} ->
          %{"body_id" => body_id, "is_prettified" => true, "has_nested" => nested_json?(text)}

        _other ->
          %{"body_id" => body_id, "is_prettified" => true}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("expand_nested_json", params, socket, %{log: log} = opts) do
    body_id = params["body_id"] || params["body-id"]

    with {:ok, :text, text} <- body_content(socket, params, opts),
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
        Logger.warning("[#{log}] Could not expand nested JSON of #{body_id}: #{inspect(other)}")
        {:noreply, notify_error(socket, "Failed to expand nested JSON")}
    end
  end

  def handle_event("collapse_nested_json", params, socket, _opts) do
    body_id = params["body_id"] || params["body-id"]

    {:noreply,
     push_event(socket, "update_body_display", %{"body_id" => body_id, "is_collapsed" => true})}
  end

  def handle_event(_event, _params, _socket, _opts), do: :unhandled

  defp open_test_editor(socket, event, id, test_type, log) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        open_new_test(socket, test_type, id, log)

      access ->
        TestWriteAccess.log_refusal("#{log} #{event}", user, tenant_id, access)
        notify_error(socket, TestWriteAccess.refusal_message(access, "create tests"))
    end
  end

  # The test editor on a test seeded from exchange `id`, as a tab after
  # this one (`Workbench.TestEditorItem`), in this tab's tenant.
  defp open_new_test(socket, test_type, id, log) do
    case TestEditorItem.new_key(%{"type" => to_string(test_type), "from_exchange" => id}) do
      {:ok, key} ->
        send(self(), {:workbench_open, key, socket.assigns.tenant_id})
        socket

      {:error, message} ->
        Logger.warning("[#{log}] Refused a new test from exchange #{id}: #{message}")
        notify_error(socket, message)
    end
  end

  # The text of a body as the details show it: the body id names the side
  # ("probe" is the request), the record id the exchange.
  defp body_content(socket, params, %{exchange: exchange_of}) do
    body_id = params["body_id"] || params["body-id"] || ""
    record_id = params["record_id"] || params["record-id"]
    body_type = if String.contains?(body_id, "response"), do: "response", else: "probe"

    case exchange_of.(record_id) do
      %{} = exchange ->
        field = if body_type == "response", do: "response_body", else: "request_body"
        scope = MaskingReveal.body_scope(socket.assigns, "http", record_id, field)
        DataMasker.get_displayable_body_content(exchange, scope, body_type)

      _not_read ->
        {:error, :not_an_open_exchange}
    end
  end

  defp nested_json?(text) do
    case Jason.decode(text) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _not_json -> false
    end
  end
end
