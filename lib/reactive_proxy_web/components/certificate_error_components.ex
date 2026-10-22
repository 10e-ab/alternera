defmodule ReactiveProxyWeb.CertificateErrorComponents do
  @moduledoc """
  Components for displaying certificate errors in the Monitor UI.
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents
  import ReactiveProxyWeb.Components.ReactiveExpandableTable
  import ReactiveProxyWeb.Components.ReactiveDetailsView
  alias Phoenix.LiveView.JS
  alias ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers

  attr :stream, :any, required: true
  attr :id, :string, default: "certificate-errors"
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :tenant_id, :string, default: nil

  attr :empty_message, :string,
    default: "No certificate errors found. All SSL/TLS connections are working correctly."

  attr :sort_field, :atom, default: :id
  attr :sort_direction, :atom, default: :desc

  attr :sort_event, :string,
    default: nil,
    doc: "Makes the sortable columns clickable; the monitor passes none, Search passes \"sort\""

  attr :sort_restricted, :boolean, default: false
  attr :unrestricted_sort_fields, :list, default: [:id]

  attr :actions, :boolean,
    default: true,
    doc:
      "Whether an expanded row offers the remedies and the Show connection button. Their events are handled by the monitor's SSL Errors tab, so a page without those handlers passes false."

  attr :can_extract, :boolean,
    default: false,
    doc:
      "Whether the remedies include Extract Cert from Host, which makes the proxy host dial the row's host. The monitor's SSL Errors tab reads the user's role once and passes it here."

  attr :target, :any,
    default: nil,
    doc: "Optional phx-target for events (e.g. @myself for LiveComponent)"

  attr :expanded_rows, :any,
    default: nil,
    doc:
      "MapSet of expanded row ids. Passing it switches the table to server-driven expansion, which is what lets an expanded row survive a re-render (the client-side hook cannot)."

  attr :table_layout, :string,
    default: nil,
    doc: "`reactive_expandable_table/1`'s `layout`: the Search page's table layout, as JSON"

  attr :column_widths_event, :string,
    default: nil,
    doc: "`reactive_expandable_table/1`'s `widths_event`"

  attr :extra_columns, :list,
    default: [],
    doc:
      "The Search page's extra columns (`ReactiveProxyWeb.Search.ExtraColumns`), hidden until a table layout shows them"

  def certificate_error_table(assigns) do
    ~H"""
    <.reactive_expandable_table
      layout={@table_layout}
      widths_event={@column_widths_event}
      id={@id}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
      rows={@stream}
      row_id={fn error -> error.id end}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event={@sort_event}
      sort_target={@target}
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={@unrestricted_sort_fields}
    >
      <:col
        label="Timestamp"
        class="hidden sm:block w-60"
        type="datetime"
        field={:occurred_at}
        sortable
      >
      </:col>
      <:col
        :let={error}
        label="Direction"
        class="hidden md:block w-32"
        field={:error_direction}
        sortable
      >
        <.direction_badge direction={error.error_direction} />
      </:col>
      <:col :let={error} label="Host" field={:host} sortable>
        <span class="font-mono truncate">{error.host}</span>
      </:col>
      <:col :let={error} label="Port" class="hidden md:block w-24" field={:port} sortable>
        {error.port}
      </:col>
      <:col
        :let={error}
        label="Error Type"
        class="hidden sm:block w-48"
        field={:error_type}
        sortable
      >
        <.error_type_badge type={error.error_type} />
      </:col>
      <:col :let={error} label="Error Message">
        <%!-- The clamp is visual only, so the element's own text is still the
              whole message: the title-from-text listener in app.js fills the
              tooltip in on first hover rather than sending it twice per row. --%>
        <div class="line-clamp-2" data-title-from-text>
          {error.error_message}
        </div>
      </:col>
      <:col
        :let={row}
        :for={extra <- @extra_columns}
        label={extra.label}
        class={extra.class}
        field={extra.field}
        sortable={extra.sortable}
      >
        <ReactiveProxyWeb.Search.ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:expanded :let={error}>
        <.certificate_error_details
          error={error}
          timezone={@timezone}
          target={@target}
          actions={@actions}
          can_extract={@can_extract}
        />
      </:expanded>
    </.reactive_expandable_table>
    """
  end

  @doc """
  The expanded details of one certificate error: the remedies menu (upstream
  rows, when `actions` is on), **Error Details**, **Certificate
  Information** and the inbound connection. Rendered under a table row and,
  on the Search page, under a tree leaf.
  """
  attr :error, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :target, :any, default: nil

  attr :actions, :boolean,
    default: true,
    doc: "Show the remedies menu and the Show connection button (see certificate_error_table/1)"

  attr :can_extract, :boolean,
    default: false,
    doc: "Offer Extract Cert from Host among the remedies (see certificate_error_table/1)"

  def certificate_error_details(assigns) do
    ~H"""
    <div id={"cert-error-details-#{@error.id}"}>
      <%!-- Actions (only for upstream errors) --%>
      <div :if={@actions and @error.error_direction == :upstream} class="flex justify-end mb-4">
        <div class="relative inline-block text-left">
          <button
            type="button"
            data-no-expand
            phx-click={
              JS.toggle(
                to: "#actions-dropdown-#{@error.id}",
                in: {"ease-out duration-100", "opacity-0 scale-95", "opacity-100 scale-100"},
                out: {"ease-in duration-75", "opacity-100 scale-100", "opacity-0 scale-95"}
              )
            }
            class="inline-flex justify-center items-center rounded-md border border-gray-300 dark:border-gray-600 shadow-sm px-4 py-2 bg-white dark:bg-gray-700 text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:focus:ring-offset-gray-800"
            id={"actions-button-#{@error.id}"}
          >
            Actions <.icon name="hero-chevron-down" class="ml-2 -mr-1 h-4 w-4" />
          </button>
          <div
            id={"actions-dropdown-#{@error.id}"}
            phx-update="ignore"
            class="hidden origin-top-right absolute right-0 mt-2 w-64 rounded-md shadow-lg bg-white dark:bg-gray-700 ring-1 ring-black ring-opacity-5 focus:outline-none z-10"
            role="menu"
          >
            <div class="py-1" role="none">
              <%!-- Mirrors the resource's can_skip_verification calculation
                  (upstream and not revoked) — a revoked cert is a security
                  issue and must never be offered a skip-list shortcut. Kept
                  as a template check because live-broadcast rows don't
                  carry loaded calculations. --%>
              <button
                :if={can_skip_verification?(@error)}
                type="button"
                data-no-expand
                phx-click="add_host_to_skip_list"
                phx-target={@target}
                phx-value-host={@error.host}
                phx-value-error-id={@error.id}
                class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600"
                role="menuitem"
              >
                <.icon name="hero-shield-exclamation" class="mr-3 h-5 w-5 text-gray-400" />
                Skip Verification for Host
              </button>
              <button
                :if={@error.server_certificate_pem}
                type="button"
                data-no-expand
                phx-click="import_certificate"
                phx-target={@target}
                phx-value-host={@error.host}
                phx-value-error-id={@error.id}
                class="group flex items-center w-full px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600"
                role="menuitem"
              >
                <.icon name="hero-document-arrow-down" class="mr-3 h-5 w-5 text-gray-400" />
                Import Certificate
              </button>
              <button
                :if={@can_extract}
                type="button"
                data-no-expand
                phx-click="extract_certificate"
                phx-target={@target}
                phx-value-host={@error.host}
                phx-value-port={@error.port}
                phx-value-error-id={@error.id}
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
      <.details_grid>
        <%!-- Left Column: Error Details --%>
        <.details_section title="Error Details">
          <.details_field
            label="Error ID"
            value={@error.id}
            id={"copy-error-id-#{@error.id}"}
            monospace
            copy
          />

          <.details_field
            label={"Occurred At (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
            value={FormatHelpers.format_timestamp(@error.occurred_at, @timezone)}
            monospace
          />

          <.details_field label="Error Type">
            <.error_type_badge type={@error.error_type} />
          </.details_field>

          <.details_field label="Direction">
            <.direction_badge direction={@error.error_direction} />
          </.details_field>

          <.details_field
            label="Host"
            value={"#{@error.host}:#{@error.port}"}
            id={"copy-host-#{@error.id}"}
            monospace
            copy
          />

          <.details_code_block
            label="Full Error Message"
            value={@error.error_message}
            id={"copy-error-#{@error.id}"}
          />

          <.details_field
            :if={Map.get(@error, :http_exchange_id)}
            label="HTTP Exchange ID"
            value={@error.http_exchange_id}
            id={"copy-http-exchange-id-#{@error.id}"}
            monospace
            copy
          />

          <.details_field
            :if={Map.get(@error, :instance_id)}
            label="Instance"
            value={@error.instance_id}
            monospace
          />
        </.details_section>

        <%!-- Right Column: Certificate Information --%>
        <.details_section title="Certificate Information">
          <.details_collapsible
            :if={@error.server_certificate_pem}
            title="Server Certificate"
            id={"cert-pem-#{@error.id}"}
            copy_text={@error.server_certificate_pem}
          >
            <pre
              tabindex="0"
              role="region"
              aria-label="Server certificate PEM"
              class="text-xs font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded overflow-x-auto max-h-40 overflow-y-auto"
            >{@error.server_certificate_pem}</pre>
          </.details_collapsible>

          <.details_collapsible
            :if={@error.server_certificate_chain != []}
            title={"Certificate Chain (#{length(@error.server_certificate_chain)} certificates)"}
            id={"cert-chain-#{@error.id}"}
            copy_text={Enum.join(@error.server_certificate_chain, "\n")}
          >
            <pre
              :for={{cert, index} <- Enum.with_index(@error.server_certificate_chain, 1)}
              tabindex="0"
              role="region"
              aria-label={"Chain certificate #{index}"}
              class="text-xs font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded overflow-x-auto max-h-40 overflow-y-auto mb-2"
            >{cert}</pre>
          </.details_collapsible>

          <.details_empty
            :if={!@error.server_certificate_pem && @error.server_certificate_chain == []}
            message="No certificate information available"
            icon="hero-document"
          />
        </.details_section>
      </.details_grid>

      <%!-- Connection Info --%>
      <div :if={Map.get(@error, :inbound_connection_id)} class="mt-4">
        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
          Connection
        </h4>
        <div class="flex items-center gap-2">
          <span class="text-xs text-gray-500 dark:text-gray-300">Inbound:</span>
          <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
            {@error.inbound_connection_id}
          </code>
          <button
            :if={@actions}
            type="button"
            data-no-expand
            phx-click="show_connection"
            phx-target={@target}
            phx-value-connection-id={@error.inbound_connection_id}
            class="inline-flex items-center px-2 py-0.5 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
          >
            Show <.icon name="hero-arrow-right" class="w-3 h-3 ml-0.5" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  @doc "The **↑ Upstream** / **↓ Client** pill."
  attr :direction, :atom, required: true

  def direction_badge(assigns) do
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

  @doc "The coloured error-type pill."
  attr :type, :atom, required: true

  def error_type_badge(assigns) do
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
        :proxy_client_cert_rejected -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
        _ -> "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"
      end
    ]}>
      {format_error_type(@type)}
    </span>
    """
  end

  @doc "The label an error type is shown with, as in the Error Type column."
  @spec error_type_label(atom()) :: String.t()
  def error_type_label(type), do: format_error_type(type)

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
  defp format_error_type(:proxy_client_cert_rejected), do: "Client Cert Rejected"
  defp format_error_type(:unknown), do: "Unknown"

  defp format_error_type(type),
    do: type |> to_string() |> String.replace("_", " ") |> String.capitalize()

  # Mirrors CertificateError's can_skip_verification calculation:
  # upstream errors only, and never for revoked certificates.
  defp can_skip_verification?(error) do
    error.error_direction == :upstream and to_string(error.error_type) != "revoked"
  end
end
