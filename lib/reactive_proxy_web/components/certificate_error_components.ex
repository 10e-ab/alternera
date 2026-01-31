defmodule ReactiveProxyWeb.CertificateErrorComponents do
  @moduledoc """
  Components for displaying certificate errors in the Monitor UI.
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents
  import ReactiveProxyWeb.Components.ReactiveExpandableTable
  alias Phoenix.LiveView.JS

  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :tenant_id, :string, default: nil

  attr :target, :any,
    default: nil,
    doc: "Optional phx-target for events (e.g. @myself for LiveComponent)"

  def certificate_error_table(assigns) do
    ~H"""
    <.reactive_expandable_table
      id="certificate-errors"
      rows={@stream}
      row_id={fn error -> error.id end}
      empty_message="No certificate errors found. All SSL/TLS connections are working correctly."
      timezone={@timezone}
    >
      <:col label="Timestamp" class="hidden sm:block w-48" type="datetime" field={:occurred_at}>
      </:col>
      <:col :let={error} label="Direction" class="hidden md:block w-32">
        <.direction_badge direction={error.error_direction} />
      </:col>
      <:col :let={error} label="Host">
        <span class="font-mono truncate">{error.host}</span>
      </:col>
      <:col :let={error} label="Port" class="hidden md:block w-24">
        {error.port}
      </:col>
      <:col :let={error} label="Error Type" class="hidden sm:block w-48">
        <.error_type_badge type={error.error_type} />
      </:col>
      <:col :let={error} label="Error Message">
        <div class="line-clamp-2" title={error.error_message}>
          {error.error_message}
        </div>
      </:col>
      <:expanded :let={error}>
        <%!-- Actions (only for upstream errors) --%>
        <div :if={error.error_direction == :upstream} class="flex justify-end mb-4">
          <div class="relative inline-block text-left">
            <button
              type="button"
              data-no-expand
              phx-click={
                JS.toggle(
                  to: "#actions-dropdown-#{error.id}",
                  in: {"ease-out duration-100", "opacity-0 scale-95", "opacity-100 scale-100"},
                  out: {"ease-in duration-75", "opacity-100 scale-100", "opacity-0 scale-95"}
                )
              }
              class="inline-flex justify-center items-center rounded-md border border-gray-300 dark:border-gray-600 shadow-sm px-4 py-2 bg-white dark:bg-gray-700 text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:focus:ring-offset-gray-800"
              id={"actions-button-#{error.id}"}
            >
              Actions <.icon name="hero-chevron-down" class="ml-2 -mr-1 h-4 w-4" />
            </button>
            <div
              id={"actions-dropdown-#{error.id}"}
              phx-update="ignore"
              class="hidden origin-top-right absolute right-0 mt-2 w-64 rounded-md shadow-lg bg-white dark:bg-gray-700 ring-1 ring-black ring-opacity-5 focus:outline-none z-10"
              role="menu"
            >
              <div class="py-1" role="none">
                <button
                  type="button"
                  data-no-expand
                  phx-click="add_host_to_skip_list"
                  phx-target={@target}
                  phx-value-host={error.host}
                  phx-value-error-id={error.id}
                  class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600"
                  role="menuitem"
                >
                  <.icon name="hero-shield-exclamation" class="mr-3 h-5 w-5 text-gray-400" />
                  Skip Verification for Host
                </button>
                <button
                  :if={error.server_certificate_pem}
                  type="button"
                  data-no-expand
                  phx-click="import_certificate"
                  phx-target={@target}
                  phx-value-host={error.host}
                  phx-value-error-id={error.id}
                  class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600"
                  role="menuitem"
                >
                  <.icon name="hero-document-arrow-down" class="mr-3 h-5 w-5 text-gray-400" />
                  Import Certificate
                </button>
                <button
                  type="button"
                  data-no-expand
                  phx-click="extract_certificate"
                  phx-target={@target}
                  phx-value-host={error.host}
                  phx-value-port={error.port}
                  phx-value-error-id={error.id}
                  class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600"
                  role="menuitem"
                >
                  <.icon name="hero-arrow-down-tray" class="mr-3 h-5 w-5 text-gray-400" />
                  Extract Cert from Host
                </button>
              </div>
            </div>
          </div>
        </div>
        <%!-- Details Content --%>
        <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
          <%!-- Left Column --%>
          <div class="space-y-4">
            <h4 class="text-xs font-semibold text-gray-700 dark:text-gray-300 uppercase tracking-wider mb-2">
              Error Details
            </h4>
            <dl class="space-y-2">
              <div>
                <dt class="text-xs text-gray-600 dark:text-gray-400">Error Type</dt>
                <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1">
                  <.error_type_badge type={error.error_type} />
                </dd>
              </div>
              <div>
                <dt class="text-xs text-gray-600 dark:text-gray-400">Direction</dt>
                <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1">
                  <.direction_badge direction={error.error_direction} />
                </dd>
              </div>
              <div>
                <dt class="text-xs text-gray-600 dark:text-gray-400">Full Error Message</dt>
                <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1 font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded">
                  {error.error_message}
                </dd>
              </div>
              <div>
                <dt class="text-xs text-gray-600 dark:text-gray-400">Host</dt>
                <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1 font-mono">
                  {error.host}:{error.port}
                </dd>
              </div>
            </dl>
          </div>
          <%!-- Right Column --%>
          <div class="space-y-4">
            <h4 class="text-xs font-semibold text-gray-700 dark:text-gray-300 uppercase tracking-wider mb-2">
              Certificate Information
            </h4>
            <div class="space-y-2">
              <div :if={error.server_certificate_pem}>
                <dt class="text-xs text-gray-600 dark:text-gray-400">Server Certificate</dt>
                <dd class="text-xs text-gray-900 dark:text-gray-100 mt-1 font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded overflow-x-auto max-h-40 overflow-y-auto">
                  <pre>{error.server_certificate_pem}</pre>
                </dd>
              </div>
              <div :if={error.server_certificate_chain != []}>
                <dt class="text-xs text-gray-600 dark:text-gray-400">
                  Certificate Chain ({length(error.server_certificate_chain)} certificates)
                </dt>
                <dd class="text-xs text-gray-900 dark:text-gray-100 mt-1 font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded overflow-x-auto max-h-40 overflow-y-auto">
                  <pre :for={cert <- error.server_certificate_chain}>{cert}</pre>
                </dd>
              </div>
              <div :if={!error.server_certificate_pem && error.server_certificate_chain == []}>
                <p class="text-sm text-gray-500 dark:text-gray-400 italic">
                  No certificate information available
                </p>
              </div>
            </div>
          </div>
        </div>
      </:expanded>
    </.reactive_expandable_table>
    """
  end

  attr :direction, :atom, required: true

  defp direction_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium",
      case @direction do
        :upstream ->
          "bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200"

        :client_handshake ->
          "bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200"

        _ ->
          "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"
      end
    ]}>
      <span class="mr-1">
        {case @direction do
          :upstream -> "↑"
          :client_handshake -> "↓"
          _ -> "?"
        end}
      </span>
      {format_direction(@direction)}
    </span>
    """
  end

  attr :type, :atom, required: true

  defp error_type_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium",
      case @type do
        :unknown_ca -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        :hostname_mismatch -> "bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"
        :expired -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        :not_yet_valid -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
        :self_signed -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
        :chain_invalid -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        :revoked -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        :handshake_timeout -> "bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"
        :protocol_version -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
        :cipher_mismatch -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
        :alert_unknown_ca -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        :alert_bad_certificate -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        :alert_certificate_expired -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        _ -> "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"
      end
    ]}>
      {format_error_type(@type)}
    </span>
    """
  end

  defp format_direction(:upstream), do: "Upstream"
  defp format_direction(:client_handshake), do: "Client"
  defp format_direction(_), do: "Unknown"

  defp format_error_type(:unknown_ca), do: "Unknown CA"
  defp format_error_type(:hostname_mismatch), do: "Hostname Mismatch"
  defp format_error_type(:expired), do: "Expired"
  defp format_error_type(:not_yet_valid), do: "Not Yet Valid"
  defp format_error_type(:self_signed), do: "Self-Signed"
  defp format_error_type(:chain_invalid), do: "Chain Invalid"
  defp format_error_type(:revoked), do: "Revoked"
  defp format_error_type(:handshake_timeout), do: "Handshake Timeout"
  defp format_error_type(:protocol_version), do: "Protocol Version"
  defp format_error_type(:cipher_mismatch), do: "Cipher Mismatch"
  defp format_error_type(:alert_unknown_ca), do: "Client: Unknown CA"
  defp format_error_type(:alert_bad_certificate), do: "Client: Bad Certificate"
  defp format_error_type(:alert_certificate_expired), do: "Client: Expired"
  defp format_error_type(:unknown), do: "Unknown"

  defp format_error_type(type),
    do: type |> to_string() |> String.replace("_", " ") |> String.capitalize()
end
