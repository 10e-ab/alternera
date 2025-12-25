defmodule ReactiveProxyWeb.CertificateErrorComponents do
  @moduledoc """
  Components for displaying certificate errors in the Monitor UI.
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents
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
    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
      <div class="overflow-x-auto">
        <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500">
            <tr>
              <th colspan="6" class="p-0">
                <div class="flex items-center w-full">
                  <%!-- Timestamp: show on sm+ --%>
                  <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Timestamp
                    <span class="text-[10px] text-gray-400 normal-case">
                      ({get_timezone_abbreviation(@timezone)})
                    </span>
                  </div>
                  <%!-- Direction: show on md+ --%>
                  <div class="hidden md:block w-32 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Direction
                  </div>
                  <%!-- Host: always visible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Host
                  </div>
                  <%!-- Port: show on md+ --%>
                  <div class="hidden md:block w-24 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Port
                  </div>
                  <%!-- Error Type: hidden on smallest screens --%>
                  <div class="hidden sm:block w-40 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Error Type
                  </div>
                  <%!-- Error Message: always visible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Error Message
                  </div>
                </div>
              </th>
            </tr>
          </thead>
          <tbody
            id="certificate-errors"
            phx-update="stream"
            phx-hook="RowExpander"
            class="bg-white dark:bg-gray-800"
          >
            <tr
              :for={{id, error} <- @stream}
              id={id}
              data-row-id={error.id}
              class={[
                "group transition-all duration-150 cursor-pointer",
                if(
                  Map.get(error, :expanded, false),
                  do: "bg-gray-50 dark:bg-gray-700",
                  else: "hover:bg-gray-50 dark:hover:bg-gray-700/50"
                )
              ]}
            >
              <td colspan="6" class="p-0">
                <%!-- Main Row Content (clickable) --%>
                <div class="main-row-content flex items-center w-full">
                  <%!-- Timestamp: show on sm+ --%>
                  <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-gray-100">
                    {format_timestamp(error.occurred_at, @timezone)}
                  </div>
                  <%!-- Direction: show on md+ --%>
                  <div class="hidden md:block w-32 flex-shrink-0 px-6 py-4 whitespace-nowrap">
                    <.direction_badge direction={error.error_direction} />
                  </div>
                  <%!-- Host: always visible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-sm text-gray-900 dark:text-gray-100 truncate">
                    <span class="font-mono">{error.host}</span>
                  </div>
                  <%!-- Port: show on md+ --%>
                  <div class="hidden md:block w-24 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-400">
                    {error.port}
                  </div>
                  <%!-- Error Type: hidden on smallest screens --%>
                  <div class="hidden sm:block w-40 flex-shrink-0 px-6 py-4 whitespace-nowrap">
                    <.error_type_badge type={error.error_type} />
                  </div>
                  <%!-- Error Message: always visible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-sm text-gray-700 dark:text-gray-300">
                    <div class="line-clamp-2" title={error.error_message}>
                      {error.error_message}
                    </div>
                  </div>
                </div>

                <%!-- Expanded Details Section --%>
                <div
                  class="row-details bg-gray-50 dark:bg-gray-800 px-6 py-4 border-t border-gray-300 dark:border-gray-600"
                  style={"display: #{if Map.get(error, :expanded, false), do: "block", else: "none"};"}
                >
                  <%!-- Collapse Button and Actions --%>
                  <div class="flex items-center justify-between mb-4">
                    <button
                      type="button"
                      class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-600 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150"
                      title="Collapse details"
                      aria-label="Collapse row details"
                    >
                      <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                      <span class="hidden sm:inline">Collapse</span>
                    </button>
                    <%!-- Actions Dropdown (only for upstream errors) --%>
                    <div
                      :if={error.error_direction == :upstream}
                      class="relative inline-block text-left"
                    >
                      <div>
                        <button
                          type="button"
                          phx-click={
                            JS.toggle(
                              to: "#actions-dropdown-#{error.id}",
                              in:
                                {"ease-out duration-100", "opacity-0 scale-95",
                                 "opacity-100 scale-100"},
                              out:
                                {"ease-in duration-75", "opacity-100 scale-100", "opacity-0 scale-95"}
                            )
                          }
                          class="inline-flex justify-center items-center w-full rounded-md border border-gray-300 dark:border-gray-600 shadow-sm px-4 py-2 bg-white dark:bg-gray-700 text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:focus:ring-offset-gray-800"
                          id={"actions-button-#{error.id}"}
                          aria-expanded="false"
                          aria-haspopup="true"
                        >
                          Actions <.icon name="hero-chevron-down" class="ml-2 -mr-1 h-4 w-4" />
                        </button>
                      </div>
                      <%!-- Dropdown menu --%>
                      <div
                        id={"actions-dropdown-#{error.id}"}
                        phx-update="ignore"
                        class="hidden origin-top-right absolute right-0 mt-2 w-64 rounded-md shadow-lg bg-white dark:bg-gray-700 ring-1 ring-black ring-opacity-5 focus:outline-none z-10"
                        role="menu"
                        aria-orientation="vertical"
                        aria-labelledby={"actions-button-#{error.id}"}
                        tabindex="-1"
                      >
                        <div class="py-1" role="none">
                          <button
                            type="button"
                            phx-click="add_host_to_skip_list"
                            phx-target={@target}
                            phx-value-host={error.host}
                            phx-value-error-id={error.id}
                            class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600 hover:text-gray-900 dark:hover:text-white"
                            role="menuitem"
                            tabindex="-1"
                          >
                            <.icon
                              name="hero-shield-exclamation"
                              class="mr-3 h-5 w-5 text-gray-400 dark:text-gray-500 group-hover:text-gray-500 dark:group-hover:text-gray-400"
                            /> Skip Verification for Host
                          </button>
                          <button
                            :if={error.server_certificate_pem}
                            type="button"
                            phx-click="import_certificate"
                            phx-target={@target}
                            phx-value-host={error.host}
                            phx-value-error-id={error.id}
                            class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600 hover:text-gray-900 dark:hover:text-white"
                            role="menuitem"
                            tabindex="-1"
                          >
                            <.icon
                              name="hero-document-arrow-down"
                              class="mr-3 h-5 w-5 text-gray-400 dark:text-gray-500 group-hover:text-gray-500 dark:group-hover:text-gray-400"
                            /> Import Certificate
                          </button>
                          <button
                            type="button"
                            phx-click="extract_certificate"
                            phx-target={@target}
                            phx-value-host={error.host}
                            phx-value-port={error.port}
                            phx-value-error-id={error.id}
                            class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600 hover:text-gray-900 dark:hover:text-white"
                            role="menuitem"
                            tabindex="-1"
                          >
                            <.icon
                              name="hero-arrow-down-tray"
                              class="mr-3 h-5 w-5 text-gray-400 dark:text-gray-500 group-hover:text-gray-500 dark:group-hover:text-gray-400"
                            /> Extract Cert from Host
                          </button>
                        </div>
                      </div>
                    </div>
                  </div>
                  <%!-- Details Content --%>
                  <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
                    <%!-- Left Column --%>
                    <div class="space-y-4">
                      <div>
                        <h4 class="text-xs font-semibold text-gray-700 dark:text-gray-300 uppercase tracking-wider mb-2">
                          Error Details
                        </h4>
                        <dl class="space-y-2">
                          <div>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">
                              Error Type
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1">
                              <.error_type_badge type={error.error_type} />
                            </dd>
                          </div>
                          <div>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">
                              Direction
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1">
                              <.direction_badge direction={error.error_direction} />
                            </dd>
                          </div>
                          <div>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">
                              Full Error Message
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1 font-mono bg-gray-100 dark:bg-gray-900 p-2 rounded">
                              {error.error_message}
                            </dd>
                          </div>
                          <div>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">Host</dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1 font-mono">
                              {error.host}:{error.port}
                            </dd>
                          </div>
                          <div>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">
                              Occurred At
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 mt-1">
                              {format_timestamp(error.occurred_at, @timezone)}
                            </dd>
                          </div>
                        </dl>
                      </div>
                    </div>
                    <%!-- Right Column --%>
                    <div class="space-y-4">
                      <div>
                        <h4 class="text-xs font-semibold text-gray-700 dark:text-gray-300 uppercase tracking-wider mb-2">
                          Certificate Information
                        </h4>
                        <div class="space-y-2">
                          <div :if={error.server_certificate_pem}>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">
                              Server Certificate
                            </dt>
                            <dd class="text-xs text-gray-900 dark:text-gray-100 mt-1 font-mono bg-gray-100 dark:bg-gray-900 p-2 rounded overflow-x-auto max-h-40 overflow-y-auto">
                              <pre>{error.server_certificate_pem}</pre>
                            </dd>
                          </div>
                          <div :if={error.server_certificate_chain != []}>
                            <dt class="text-xs text-gray-600 dark:text-gray-400">
                              Certificate Chain ({length(error.server_certificate_chain)} certificates)
                            </dt>
                            <dd class="text-xs text-gray-900 dark:text-gray-100 mt-1 font-mono bg-gray-100 dark:bg-gray-900 p-2 rounded overflow-x-auto max-h-40 overflow-y-auto">
                              <pre :for={cert <- error.server_certificate_chain}>{cert}
                              </pre>
                            </dd>
                          </div>
                          <div :if={
                            !error.server_certificate_pem && error.server_certificate_chain == []
                          }>
                            <p class="text-sm text-gray-500 dark:text-gray-400 italic">
                              No certificate information available
                            </p>
                          </div>
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <%!-- Empty State --%>
      <div
        :if={@displayed_count == 0}
        class="text-center py-12 px-4 text-gray-500 dark:text-gray-400"
      >
        <svg
          class="mx-auto h-12 w-12 text-gray-400"
          fill="none"
          viewBox="0 0 24 24"
          stroke="currentColor"
          aria-hidden="true"
        >
          <path
            stroke-linecap="round"
            stroke-linejoin="round"
            stroke-width="2"
            d="M9 12l2 2 4-4m5.618-4.016A11.955 11.955 0 0112 2.944a11.955 11.955 0 01-8.618 3.04A12.02 12.02 0 003 9c0 5.591 3.824 10.29 9 11.622 5.176-1.332 9-6.03 9-11.622 0-1.042-.133-2.052-.382-3.016z"
          />
        </svg>
        <h3 class="mt-2 text-sm font-medium text-gray-900 dark:text-gray-100">
          No certificate errors
        </h3>
        <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
          All SSL/TLS connections are working correctly
        </p>
      </div>
    </div>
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

  defp format_timestamp(datetime, timezone) do
    datetime
    |> DateTime.shift_zone!(timezone)
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end

  defp get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _} ->
        # Fallback to extracting city name if timezone lookup fails
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end
end
