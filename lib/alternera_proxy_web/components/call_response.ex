defmodule AlterneraProxyWeb.Components.CallResponse do
  @moduledoc """
  What one HTTP call of a pipeline step answered, under its line in the
  step's `calls` (`PipelineExecutionComponents.step_outcomes/1`, a Request
  or an External step): a "Response" toggle that opens the call's status,
  Content-Type and body.

  The execution's summary keeps the call's line only (method, URL, status,
  time and the id of the exchange the call recorded); the response is read
  from that exchange (`AlterneraProxy.Proxy.HttpExchange`) when the viewer
  opens the toggle, never before and never into the summary. It is read as
  the viewer (`actor` in `tenant_id`), so an exchange they may not read
  answers as one that is gone, and the body is shown through
  `AlterneraDetailsView.body_display/1` masked by the tenant's body patterns,
  as the monitor's and the search page's exchange details show it: pretty
  JSON, text, a binary body's size and hex preview, the note on a body
  recorded only in part. Its Prettify / Raw buttons are off (they re-read
  the body through the host page's events); its Download button comes here
  (`AlterneraProxyWeb.Live.Shared.BodyDownload`, which masks the same way).

  An exchange that is gone (deleted, past retention) says so in the panel;
  a read that failed says that. Both are logged.

  The component's `id` is the panel's DOM id; the toggle is `<id>-toggle`.
  Hosts that cannot say who is viewing do not render it
  (`step_outcomes/1`'s `call_responses`).
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.Components.AlterneraDetailsView, only: [body_display: 1]
  import AlterneraProxyWeb.NotificationHelpers, only: [notify_error: 2]

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.Live.Shared.BodyDownload

  @impl true
  def mount(socket) do
    {:ok, assign(socket, open: false, read: nil)}
  end

  @impl true
  def update(assigns, socket) do
    {:ok,
     assign(socket,
       id: assigns.id,
       exchange_id: to_string(assigns.exchange_id),
       actor: assigns.actor,
       tenant_id: assigns.tenant_id
     )}
  end

  @impl true
  def handle_event("toggle", _params, %{assigns: %{open: true}} = socket),
    do: {:noreply, assign(socket, open: false, read: nil)}

  # Read again on every opening: the exchange may have gone since.
  def handle_event("toggle", _params, socket) do
    %{exchange_id: exchange_id, actor: actor, tenant_id: tenant_id} = socket.assigns
    {:noreply, assign(socket, open: true, read: read(exchange_id, actor, tenant_id))}
  end

  # A file-stored or binary body's Download, as on the monitor.
  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    %{actor: actor, tenant_id: tenant_id} = socket.assigns

    case BodyDownload.prepare(record_id, type, actor, tenant_id) do
      {:ok, payload} -> {:noreply, push_event(socket, "download", payload)}
      {:error, message} -> {:noreply, notify_error(socket, message)}
      :ignore -> {:noreply, socket}
    end
  end

  defp read(exchange_id, actor, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: actor, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        if not_found?(error) do
          Logger.warning(
            "[CallResponse] The exchange #{exchange_id} of a pipeline step's call is not stored " <>
              "(or not readable by the viewer) in tenant #{inspect(tenant_id)}"
          )

          :not_found
        else
          Logger.error(
            "[CallResponse] Failed to read the exchange #{exchange_id} of a pipeline step's call " <>
              "in tenant #{inspect(tenant_id)}: #{inspect(error)}"
          )

          :error
        end
    end
  end

  defp not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(_error), do: false

  @impl true
  def render(assigns) do
    ~H"""
    <div data-call-response={@exchange_id} class="font-sans">
      <%!-- <.disclosure_chevron> is fine here although the call lines
           render inside stream rows: a LiveComponent's render is change
           tracked on its own (CLAUDE.md's carve-out is about the row). --%>
      <button
        type="button"
        id={"#{@id}-toggle"}
        phx-click="toggle"
        phx-target={@myself}
        aria-expanded={to_string(@open)}
        aria-controls={@id}
        data-no-expand
        title="What the call answered, from its exchange"
        class="inline-flex items-center gap-0.5 rounded text-xs font-medium text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white"
      >
        <.disclosure_chevron open={@open} size={:sm} /> Response
      </button>
      <div
        id={@id}
        hidden={!@open}
        data-state={state(@read)}
        class="mt-1 ml-4 pl-2 border-l border-gray-200 dark:border-gray-700 space-y-2 break-normal"
      >
        <%= if @open do %>
          <%= case @read do %>
            <% {:ok, exchange} -> %>
              <.alternera_detail_list layout="inline" size="xs" label_width="w-24">
                <:item label="Status" class="font-mono">
                  <span id={"#{@id}-status"}>{status_text(exchange)}</span>
                </:item>
                <:item label="Content-Type" class="font-mono break-all">
                  <span id={"#{@id}-content-type"}>{content_type(exchange) || "none"}</span>
                </:item>
              </.alternera_detail_list>
              <p
                :if={is_nil(exchange.status_code)}
                class="text-xs text-gray-500 dark:text-gray-300 italic"
              >
                No response was recorded.
              </p>
              <.body_display
                :if={not is_nil(exchange.status_code)}
                record={exchange}
                tenant_id={exchange.tenant_id}
                body_type="response"
                id={"#{@id}-body"}
                body_id={"#{@id}-body-content"}
                format_controls={false}
                download_target={@myself}
              />
            <% :not_found -> %>
              <p id={"#{@id}-gone"} class="text-xs text-gray-600 dark:text-gray-300">
                The call's exchange is no longer stored, so its response cannot be shown.
              </p>
            <% _error -> %>
              <p id={"#{@id}-error"} role="alert" class="text-xs text-red-600 dark:text-red-400">
                Could not read the call's exchange.
              </p>
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  defp state(nil), do: "unread"
  defp state({:ok, _exchange}), do: "ok"
  defp state(:not_found), do: "gone"
  defp state(:error), do: "error"

  defp status_text(%{status_code: nil}), do: "no response"
  defp status_text(%{status_code: status}), do: to_string(status)

  defp content_type(%{response_content_type: type}) when is_binary(type) and type != "", do: type

  defp content_type(%{response_headers: %{} = headers}) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(to_string(name)) == "content-type", do: header_text(value)
    end)
  end

  defp content_type(_exchange), do: nil

  defp header_text([value | _]), do: to_string(value)
  defp header_text(value), do: to_string(value)
end
