defmodule AlterneraWeb.Components.ConnectionComponents do
  @moduledoc """
  Components for displaying inbound and outbound connections in the Monitor UI.
  """
  use Phoenix.Component
  import AlterneraWeb.Components.Duration, only: [format_us: 1, format_ms: 1]
  import AlterneraWeb.CoreComponents, only: [icon: 1]
  import AlterneraWeb.Components.AlterneraExpandableTable
  import AlterneraWeb.Components.AlterneraDetailsView
  alias Alternera.SSL.KeyExchange
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  import AlterneraWeb.ProxyMonitor.Shared.FormatHelpers, only: [format_bytes: 1]
  alias AlterneraWeb.Search.SpanLink

  # --- Inbound connection table ---

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :target, :any, default: nil
  attr :empty_message, :string, default: "No inbound connections found."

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
      "Whether the traffic buttons are the monitor's `show_traffic` events. A page without that handler passes false and gets links to the Search page's types instead (`AlterneraWeb.Search.SpanLink`)."

  attr :expanded_rows, :any,
    default: nil,
    doc:
      "MapSet of expanded row ids. Passing it switches the table to server-driven expansion, which is what lets an expanded row survive a re-render (the client-side hook cannot)."

  attr :table_layout, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `layout`: the Search page's table layout, as JSON"

  attr :column_widths_event, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `widths_event`"

  attr :extra_columns, :list,
    default: [],
    doc:
      "The Search page's extra columns (`AlterneraWeb.Search.ExtraColumns`), hidden until a table layout shows them"

  attr :operator, :boolean,
    default: false,
    doc:
      "The viewer runs the installation (`BlockedAddressNote.operator?/1`); see `inbound_connection_details/1`"

  def inbound_connection_table(assigns) do
    ~H"""
    <%!-- Distinct table id per direction: the ResizableTable hook keys its
          persisted column widths, injected stylesheet, and stale-width scrub
          by this id. Sharing one id between the two tables let a stale pixel
          width for an outbound-only column survive the mount-time scrub
          (which only sees the inbound columns) and pin the outbound Host
          column, so the table stopped filling the screen. --%>
    <.alternera_expandable_table
      layout={@table_layout}
      widths_event={@column_widths_event}
      id={@dom_prefix <> "connections-stream-inbound"}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
      rows={@stream}
      row_id={fn conn -> conn.id end}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event={@sort_event}
      sort_target={@target}
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={@unrestricted_sort_fields}
    >
      <%!-- Column widths fit their content, and the columns that matter
           least appear only on wider screens, so the host column, the one
           that grows, keeps room at every width: Key Exchange from lg, TLS
           and Duration from xl, Handshake and To proxy from 2xl, Close Reason
           from 1800 px (2xl on the outbound table, which has fewer columns).
           The expanded row shows them all. --%>
      <:col label="Connected" class="w-60" type="datetime" field={:connected_at} sortable></:col>
      <:col :let={conn} label="Type" class="w-28" field={:connection_type} sortable>
        <.connection_type_badge type={conn.connection_type} />
      </:col>
      <:col :let={conn} label="Client IP" class="w-36">
        <span class="font-mono text-xs">{conn.client_ip}</span>
      </:col>
      <:col :let={conn} label="Target Host" field={:target_host} sortable>
        <span class="font-mono text-xs truncate">
          {conn.target_host}{if conn.target_port, do: ":#{conn.target_port}", else: ""}
        </span>
      </:col>
      <:col :let={conn} label="TLS" class="hidden xl:block w-20">
        {conn.tls_version || "-"}
      </:col>
      <%!-- Its own column, so the key exchange can be read down the list at a
           glance; empty for a row without TLS or without a recorded group. --%>
      <:col :let={conn} label="Key Exchange" class="hidden lg:block w-36">
        <.key_exchange_badge
          tls_version={conn.tls_version}
          key_exchange={conn[:key_exchange]}
          would_refuse={conn[:key_exchange_would_refuse] == true}
        />
      </:col>
      <%!-- Inbound only, and deliberately its OWN column rather than sharing
            the TLS one (feature 029). Two orthogonal facts were being read as
            one: the version answers "how strong", this answers "which hop".
            Sharing a cell rendered "mTLS 1.3", which reads as a version of
            mTLS, on rows whose upstream hop was in fact cleartext. The header
            names the hop, so the value can only be read against it. --%>
      <:col :let={conn} label="To proxy" class="hidden 2xl:block w-28">
        <.proxy_leg_badge
          tls_to_proxy={conn[:tls_to_proxy]}
          client_cert_fingerprint={conn[:client_cert_fingerprint]}
        />
      </:col>
      <:col :let={conn} label="Handshake" class="hidden 2xl:block w-32">
        {format_us(conn.handshake_duration_us)}
      </:col>
      <:col :let={conn} label="Duration" class="hidden xl:block w-28">
        <.connection_duration
          id={@dom_prefix <> conn.id}
          connected_at={conn.connected_at}
          disconnected_at={conn.disconnected_at}
        />
      </:col>
      <:col :let={conn} label="Status" class="w-24">
        <.connection_status_badge
          connected_at={conn.connected_at}
          disconnected_at={conn.disconnected_at}
          close_reason={conn.close_reason}
        />
      </:col>
      <:col :let={conn} label="Close Reason" class="hidden min-[1800px]:block w-44">
        <span class="text-xs text-gray-500 dark:text-gray-300 truncate">
          {format_close_reason(conn.close_reason)}
        </span>
      </:col>
      <:col
        :let={row}
        :for={extra <- @extra_columns}
        label={extra.label}
        class={extra.class}
        field={extra.field}
        sortable={extra.sortable}
      >
        <AlterneraWeb.Search.ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:expanded :let={conn}>
        <.inbound_connection_details
          dom_prefix={@dom_prefix}
          conn={conn}
          timezone={@timezone}
          target={@target}
          actions={@actions}
          operator={@operator}
        />
      </:expanded>
    </.alternera_expandable_table>
    """
  end

  # --- Outbound connection table ---

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :target, :any, default: nil
  attr :empty_message, :string, default: "No outbound connections found."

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
      "Whether the traffic buttons are the monitor's `show_traffic` events. A page without that handler passes false and gets links to the Search page's types instead (`AlterneraWeb.Search.SpanLink`)."

  attr :expanded_rows, :any,
    default: nil,
    doc: "MapSet of expanded row ids — see inbound_connection_table/1."

  attr :table_layout, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `layout`: the Search page's table layout, as JSON"

  attr :column_widths_event, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `widths_event`"

  attr :extra_columns, :list,
    default: [],
    doc:
      "The Search page's extra columns (`AlterneraWeb.Search.ExtraColumns`), hidden until a table layout shows them"

  def outbound_connection_table(assigns) do
    ~H"""
    <%!-- See the inbound table above for why the id is per-direction. --%>
    <.alternera_expandable_table
      layout={@table_layout}
      widths_event={@column_widths_event}
      id={@dom_prefix <> "connections-stream-outbound"}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
      rows={@stream}
      row_id={fn conn -> conn.id end}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event={@sort_event}
      sort_target={@target}
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={@unrestricted_sort_fields}
    >
      <:col label="Connected" class="w-60" type="datetime" field={:connected_at} sortable></:col>
      <:col :let={conn} label="Pool" class="w-24" field={:pool_type} sortable>
        <.pool_type_badge type={conn.pool_type} />
      </:col>
      <:col :let={conn} label="Host" field={:host} sortable>
        <span class="font-mono text-xs truncate">
          {conn.host}:{conn.port}
        </span>
      </:col>
      <:col :let={conn} label="Type" class="w-20">
        <.connection_type_badge type={conn.connection_type} />
      </:col>
      <:col :let={conn} label="TLS" class="hidden xl:block w-20">
        {conn.tls_version || "-"}
      </:col>
      <%!-- Its own column, so the key exchange can be read down the list at a
           glance; empty for a row without TLS or without a recorded group. --%>
      <:col :let={conn} label="Key Exchange" class="hidden lg:block w-36">
        <.key_exchange_badge
          tls_version={conn.tls_version}
          key_exchange={conn[:key_exchange]}
          would_refuse={conn[:key_exchange_would_refuse] == true}
        />
      </:col>
      <:col :let={conn} label="Handshake" class="hidden 2xl:block w-32">
        {format_us(conn.handshake_duration_us)}
      </:col>
      <:col :let={conn} label="Duration" class="hidden xl:block w-28">
        <.connection_duration
          id={@dom_prefix <> conn.id}
          connected_at={conn.connected_at}
          disconnected_at={conn.disconnected_at}
        />
      </:col>
      <:col :let={conn} label="Status" class="w-24">
        <.connection_status_badge
          connected_at={conn.connected_at}
          disconnected_at={conn.disconnected_at}
          close_reason={conn.close_reason}
        />
      </:col>
      <:col :let={conn} label="Close Reason" class="hidden 2xl:block w-44">
        <span class="text-xs text-gray-500 dark:text-gray-300 truncate">
          {format_close_reason(conn.close_reason)}
        </span>
      </:col>
      <:col
        :let={row}
        :for={extra <- @extra_columns}
        label={extra.label}
        class={extra.class}
        field={extra.field}
        sortable={extra.sortable}
      >
        <AlterneraWeb.Search.ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:expanded :let={conn}>
        <.outbound_connection_details
          dom_prefix={@dom_prefix}
          conn={conn}
          timezone={@timezone}
          target={@target}
          actions={@actions}
        />
      </:expanded>
    </.alternera_expandable_table>
    """
  end

  @doc """
  The expanded details of one inbound connection, under a table row or,
  on the Search page, under a tree leaf. `actions` as on
  `inbound_connection_table/1`.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :conn, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :target, :any, default: nil
  attr :actions, :boolean, default: true

  attr :operator, :boolean,
    default: false,
    doc:
      "The viewer runs the installation (`BlockedAddressNote.operator?/1`): a connection the SSRF guard closed shows the allowlist"

  def inbound_connection_details(assigns) do
    ~H"""
    <div id={"#{@dom_prefix}conn-details-#{@conn.id}"}>
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-6 items-start">
        <div class="space-y-6">
          <.details_section title="Connection Details">
            <.details_field label="Connection ID" value={@conn.connection_id} monospace />
            <.details_field
              label={"Connected At (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
              value={FormatHelpers.format_timestamp(@conn.connected_at, @timezone)}
              monospace
            />
            <.details_field
              :if={@conn.disconnected_at}
              label={"Disconnected At (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
              value={FormatHelpers.format_timestamp(@conn.disconnected_at, @timezone)}
              monospace
            />
            <.details_field label="Duration">
              <.connection_duration
                id={"#{@dom_prefix}#{@conn.id}-details"}
                connected_at={@conn.connected_at}
                disconnected_at={@conn.disconnected_at}
              />
            </.details_field>
            <.details_field
              label="Client"
              value={"#{@conn.client_ip}:#{@conn.client_port || "?"}"}
              monospace
            />
            <.details_field
              :if={@conn[:local_ip]}
              label="Local Address"
              value={"#{@conn.local_ip}:#{@conn.local_port || "?"}"}
              monospace
            />
            <.details_field
              :if={@conn.target_host}
              label="Target"
              value={"#{@conn.target_host}:#{@conn.target_port || "?"}"}
              monospace
            />
            <.details_field label="Type">
              <.connection_type_badge type={@conn.connection_type} />
            </.details_field>
            <%!-- Auth Method / Client moved to the "Client identity"
                section below, next to the certificate that proved them. --%>
            <.details_field
              :if={@conn.close_reason}
              label="Close Reason"
              value={format_close_reason(@conn.close_reason)}
            />
            <%!-- A tunnel the SSRF guard refused: which host to allow, and
                  how (the allowlist itself for the operator only). --%>
            <BlockedAddressNote.connection_note
              conn={@conn}
              operator={@operator}
              id={"#{@dom_prefix}conn-blocked-address-note-#{@conn.id}"}
            />
            <.details_field
              :if={@conn[:close_initiator]}
              label="Closed By"
              value={String.capitalize(@conn.close_initiator)}
            />
            <.details_field
              :if={@conn[:goaway_error_code]}
              label="GOAWAY Code"
              value={@conn.goaway_error_code}
              monospace
            />
            <%!-- nil = the connection never carried a request (e.g. a
                browser speculative preconnect) --%>
            <.details_field
              :if={@conn[:time_to_first_request_ms]}
              label="First Request After"
              value={format_ms(@conn.time_to_first_request_ms)}
            />
            <.details_field
              :if={@conn[:idle_ms_at_close]}
              label="Idle At Close"
              value={format_ms(@conn.idle_ms_at_close)}
            />
            <.details_field
              :if={@conn[:instance_id]}
              label="Instance"
              value={@conn.instance_id}
              monospace
            />
          </.details_section>

          <%!-- Who was on the other end, and how they proved it. These four
              facts used to be split between Connection Details (auth
              method, client) and TLS Details (certificate, TLS to
              proxy), so answering "who was this?" meant reading two
              sections. TLS Details keeps the crypto facts — version,
              cipher, ALPN — which describe the pipe, not the peer.
              Hidden entirely when nothing identified the client. --%>
          <.details_section
            :if={
              @conn.auth_method || @conn[:client_id] || @conn[:tls_to_proxy] ||
                @conn[:client_cert_fingerprint]
            }
            title="Client Identity"
          >
            <.details_field
              :if={@conn.auth_method}
              label="Auth Method"
              value={String.upcase(to_string(@conn.auth_method))}
            />
            <%!-- display_name is set by the page from the clients the
                viewer may read (Client's read policy); a viewer without
                that roster, or a deleted user's connection, shows the raw id --%>
            <.details_field
              :if={@conn[:client_id]}
              label="Client"
              value={@conn[:client_display_name] || @conn.client_id}
              monospace={is_nil(@conn[:client_display_name])}
            />
            <%!-- Secure forward-proxy ingress (feature 029): whether the
                client dialed the PROXY itself over TLS, as opposed to TLS
                the proxy terminated via CONNECT MITM. Unconditional — the
                "plain" answer is as much a fact as the other two, and the
                label matches the row column so the two read as one idea. --%>
            <.details_field label="To Proxy">
              <.proxy_leg_badge
                tls_to_proxy={@conn[:tls_to_proxy]}
                client_cert_fingerprint={@conn[:client_cert_fingerprint]}
              />
            </.details_field>
            <.details_field
              :if={@conn[:client_cert_fingerprint]}
              label="Client Cert Fingerprint"
              value={@conn.client_cert_fingerprint}
              monospace
            />
          </.details_section>
        </div>

        <div class="space-y-6">
          <.details_section title="Traffic">
            <%!-- Client-advertised HTTP/2 SETTINGS. Only meaningful once the
                client actually established an H2 session (sent its preface +
                SETTINGS). A connection that ALPN-negotiated h2 but timed out
                before the preface sent no SETTINGS at all, so we must not
                render a SETTINGS-derived claim for it (see
                h2_session_established?/1). When a session WAS established
                and MAX_CONCURRENT_STREAMS was omitted, RFC 9113 §6.5.2 says
                there is no limit — Chrome always omits it (it only caps
                server push, which Chrome disables). --%>
            <.details_field
              :if={h2_connection?(@conn)}
              label="Client Max Streams"
              value={client_max_streams_display(@conn)}
            />
            <.details_field
              :if={@conn[:client_initial_window_size]}
              label="Client Window Size"
              value={format_bytes(@conn.client_initial_window_size)}
            />
            <.details_field
              :if={(@conn[:total_request_count] || 0) > 0}
              label="Requests"
              value={to_string(@conn.total_request_count)}
            />
            <%!-- Only shown for CLOSED HTTP/2 connections: the value is final
                there (0 included). Active rows don't show it — the counter
                is only flushed to the row periodically, so a live value
                could be stale and mislead during an incident. Stream
                refusal is an HTTP/2 concept (h2c rows are type "http2";
                TLS-h2 rows are "https" + ALPN "h2"), so H1 rows skip it. --%>
            <.details_field
              :if={@conn[:disconnected_at] != nil and h2_connection?(@conn)}
              label="Streams Refused"
              value={format_streams_refused(@conn)}
            />
            <.details_field
              :if={(@conn[:bytes_received] || 0) > 0}
              label="Bytes Received"
              value={format_bytes(@conn.bytes_received)}
            />
            <.details_field
              :if={(@conn[:bytes_sent] || 0) > 0}
              label="Bytes Sent"
              value={format_bytes(@conn.bytes_sent)}
            />
          </.details_section>

          <.details_section title="TLS Details">
            <%= if @conn.tls_version do %>
              <.details_field label="TLS Version" value={@conn.tls_version} />
              <%!-- "TLS to Proxy" and the client certificate now live in the
                  "Client Identity" section: they describe the peer, while
                  what remains here describes the pipe. --%>
              <.details_field
                :if={@conn.cipher_suite}
                label="Cipher Suite"
                value={@conn.cipher_suite}
                monospace
              />
              <.key_exchange_field conn={@conn} />
              <.details_field
                :if={is_boolean(@conn[:client_offered_post_quantum])}
                label="Client Offered"
                value={client_offer_display(@conn.client_offered_post_quantum)}
              />
              <.details_field
                :if={@conn.alpn_protocol}
                label="ALPN Protocol"
                value={@conn.alpn_protocol}
              />
              <.details_field
                :if={@conn.sni_hostname}
                label="SNI Hostname"
                value={@conn.sni_hostname}
                monospace
              />
              <.details_field
                :if={@conn.handshake_duration_us}
                label="Handshake Duration"
                value={"#{format_us(@conn.handshake_duration_us)}"}
              />
              <%!-- nil = unknown (e.g. passthrough rows, where we never
                  terminate TLS) — omitted rather than shown as a claim --%>
              <.details_field
                :if={is_boolean(@conn[:tls_session_resumed])}
                label="Session Resumption"
                value={session_resumption_display(@conn.tls_session_resumed)}
              />
              <.details_field
                :if={@conn.proxy_cert_subject}
                label="Proxy Cert Subject"
                value={@conn.proxy_cert_subject}
              />
              <.details_field
                :if={@conn.proxy_cert_fingerprint}
                label="Proxy Cert Fingerprint"
                value={@conn.proxy_cert_fingerprint}
                monospace
              />
              <.details_field
                :if={@conn[:proxy_cert_valid_until]}
                label={"Proxy Cert Valid Until (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
                value={FormatHelpers.format_timestamp(@conn.proxy_cert_valid_until, @timezone)}
                monospace
              />
              <.details_field
                :if={@conn.server_cert_subject}
                label="Server Cert Subject"
                value={@conn.server_cert_subject}
              />
              <.details_field
                :if={@conn.server_cert_issuer}
                label="Server Cert Issuer"
                value={@conn.server_cert_issuer}
              />
              <.details_field
                :if={@conn.server_cert_fingerprint}
                label="Server Cert Fingerprint"
                value={@conn.server_cert_fingerprint}
                monospace
              />
            <% else %>
              <.details_empty message="No TLS (plain HTTP connection)" icon="hero-lock-open" />
            <% end %>
          </.details_section>
        </div>
      </div>

      <div
        :if={!@actions and @conn.connection_type != "passthrough"}
        class="flex gap-2 flex-wrap mt-4"
      >
        <.link
          navigate={SpanLink.path("http", "connection_id", @conn.id, @conn, @timezone)}
          id={"#{@dom_prefix}conn-http-link-#{@conn.id}"}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-document-text" class="w-4 h-4 mr-1" /> HTTP Traffic
        </.link>
        <.link
          navigate={
            SpanLink.path("websocket_sessions", "inbound_connection_id", @conn.id, @conn, @timezone)
          }
          id={"#{@dom_prefix}conn-ws-link-#{@conn.id}"}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-arrows-right-left" class="w-4 h-4 mr-1" /> WebSocket Sessions
        </.link>
        <.link
          navigate={SpanLink.path("ssl_errors", "inbound_connection_id", @conn.id, @conn, @timezone)}
          id={"#{@dom_prefix}conn-ssl-link-#{@conn.id}"}
          class="alternera-btn alternera-btn-danger alternera-btn-sm"
        >
          <.icon name="hero-shield-exclamation" class="w-4 h-4 mr-1" /> SSL Errors
        </.link>
      </div>
      <div
        :if={@actions and @conn.connection_type != "passthrough"}
        class="flex gap-2 flex-wrap mt-4"
      >
        <button
          type="button"
          phx-click="show_traffic"
          phx-target={@target}
          phx-value-connection-id={@conn.id}
          phx-value-type="inbound"
          phx-value-tab="http"
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
          data-no-expand="true"
        >
          <.icon name="hero-document-text" class="w-4 h-4 mr-1" /> HTTP Traffic
        </button>
        <button
          type="button"
          phx-click="show_traffic"
          phx-target={@target}
          phx-value-connection-id={@conn.id}
          phx-value-type="inbound"
          phx-value-tab="websocket"
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
          data-no-expand="true"
        >
          <.icon name="hero-arrows-right-left" class="w-4 h-4 mr-1" /> WebSocket Sessions
        </button>
        <button
          type="button"
          phx-click="show_traffic"
          phx-target={@target}
          phx-value-connection-id={@conn.id}
          phx-value-type="inbound"
          phx-value-tab="ssl_errors"
          class="alternera-btn alternera-btn-danger alternera-btn-sm"
          data-no-expand="true"
        >
          <.icon name="hero-shield-exclamation" class="w-4 h-4 mr-1" /> SSL Errors
        </button>
      </div>
    </div>
    """
  end

  @doc """
  The expanded details of one outbound connection, under a table row or,
  on the Search page, under a tree leaf. `actions` as on
  `outbound_connection_table/1`.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :conn, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :target, :any, default: nil
  attr :actions, :boolean, default: true

  def outbound_connection_details(assigns) do
    ~H"""
    <div id={"#{@dom_prefix}conn-details-#{@conn.id}"}>
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-6 items-start">
        <div class="space-y-6">
          <.details_section title="Connection Details">
            <%!-- Outbound rows have no numeric per-connection id; the row
                UUID is what the Connection ID filter searches. --%>
            <.details_field label="Connection ID" value={@conn.id} monospace />
            <.details_field
              label={"Connected At (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
              value={FormatHelpers.format_timestamp(@conn.connected_at, @timezone)}
              monospace
            />
            <.details_field
              :if={@conn.disconnected_at}
              label={"Disconnected At (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
              value={FormatHelpers.format_timestamp(@conn.disconnected_at, @timezone)}
              monospace
            />
            <.details_field label="Duration">
              <.connection_duration
                id={"#{@dom_prefix}#{@conn.id}-details"}
                connected_at={@conn.connected_at}
                disconnected_at={@conn.disconnected_at}
              />
            </.details_field>
            <.details_field label="Host" value={"#{@conn.host}:#{@conn.port}"} monospace />
            <.details_field label="Type" value={to_string(@conn.connection_type)} />
            <.details_field label="Pool Type">
              <.pool_type_badge type={@conn.pool_type} />
            </.details_field>
            <.details_field
              :if={@conn.close_reason}
              label="Close Reason"
              value={format_close_reason(@conn.close_reason)}
            />
            <.details_field
              :if={@conn[:goaway_error_code]}
              label="GOAWAY Code"
              value={@conn.goaway_error_code}
              monospace
            />
            <.details_field
              :if={@conn[:tcp_connect_duration_us]}
              label="TCP Connect"
              value={format_us(@conn.tcp_connect_duration_us)}
            />
            <.details_field
              :if={@conn[:instance_id]}
              label="Instance"
              value={@conn.instance_id}
              monospace
            />
          </.details_section>
        </div>

        <div class="space-y-6">
          <.details_section title="Traffic">
            <.details_field
              :if={@conn.max_concurrent_streams}
              label="Max Concurrent Streams"
              value={to_string(@conn.max_concurrent_streams)}
            />
            <.details_field
              :if={@conn[:initial_window_size]}
              label="Initial Window Size"
              value={format_bytes(@conn.initial_window_size)}
            />
            <.details_field
              :if={(@conn[:total_request_count] || 0) > 0}
              label="Requests"
              value={to_string(@conn.total_request_count)}
            />
            <.details_field
              :if={(@conn[:connection_reuse_count] || 0) > 0}
              label="Connection Reuses"
              value={to_string(@conn.connection_reuse_count)}
            />
            <.details_field
              :if={(@conn[:bytes_received] || 0) > 0}
              label="Bytes Received"
              value={format_bytes(@conn.bytes_received)}
            />
            <.details_field
              :if={(@conn[:bytes_sent] || 0) > 0}
              label="Bytes Sent"
              value={format_bytes(@conn.bytes_sent)}
            />
          </.details_section>

          <.details_section title="TLS Details">
            <%= if @conn.tls_version do %>
              <.details_field label="TLS Version" value={@conn.tls_version} />
              <.details_field
                :if={@conn.cipher_suite}
                label="Cipher Suite"
                value={@conn.cipher_suite}
                monospace
              />
              <.key_exchange_field conn={@conn} />
              <.details_field
                :if={@conn.alpn_protocol}
                label="ALPN Protocol"
                value={@conn.alpn_protocol}
              />
              <.details_field
                :if={@conn.handshake_duration_us}
                label="Handshake Duration"
                value={"#{format_us(@conn.handshake_duration_us)}"}
              />
              <.details_field
                :if={is_boolean(@conn[:tls_session_resumed])}
                label="Session Resumption"
                value={session_resumption_display(@conn.tls_session_resumed)}
              />
              <.details_field
                :if={@conn.server_cert_subject}
                label="Server Cert Subject"
                value={@conn.server_cert_subject}
              />
              <.details_field
                :if={@conn.server_cert_issuer}
                label="Server Cert Issuer"
                value={@conn.server_cert_issuer}
              />
              <.details_field
                :if={@conn.server_cert_fingerprint}
                label="Server Cert Fingerprint"
                value={@conn.server_cert_fingerprint}
                monospace
              />
              <.details_field
                :if={@conn[:server_cert_valid_from]}
                label={"Cert Valid From (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
                value={FormatHelpers.format_timestamp(@conn.server_cert_valid_from, @timezone)}
                monospace
              />
              <.details_field
                :if={@conn[:server_cert_valid_until]}
                label={"Cert Valid Until (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
                value={FormatHelpers.format_timestamp(@conn.server_cert_valid_until, @timezone)}
                monospace
              />
              <.details_field
                :if={@conn[:server_cert_san]}
                label="Subject Alt Names"
                value={@conn.server_cert_san}
              />
              <.details_field
                :if={@conn.server_cert_key_type && @conn.server_cert_key_type != "unknown"}
                label="Key"
                value={"#{@conn.server_cert_key_type} #{@conn.server_cert_key_size || ""}"}
              />
            <% else %>
              <.details_empty message="No TLS (plain HTTP connection)" icon="hero-lock-open" />
            <% end %>
          </.details_section>
        </div>
      </div>

      <div :if={!@actions} class="flex gap-2 mt-4">
        <.link
          navigate={SpanLink.path("http", "connection_id", @conn.id, @conn, @timezone)}
          id={"#{@dom_prefix}conn-http-link-#{@conn.id}"}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-document-text" class="w-4 h-4 mr-1" /> HTTP Traffic
        </.link>
      </div>
      <div :if={@actions} class="flex gap-2 mt-4">
        <button
          type="button"
          phx-click="show_traffic"
          phx-target={@target}
          phx-value-connection-id={@conn.id}
          phx-value-type="outbound"
          phx-value-tab="http"
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
          data-no-expand="true"
        >
          <.icon name="hero-document-text" class="w-4 h-4 mr-1" /> HTTP Traffic
        </button>
      </div>
    </div>
    """
  end

  # --- Badge components ---

  attr :type, :any, required: true

  def connection_type_badge(assigns) do
    type_str = to_string(assigns.type)
    assigns = assign(assigns, :type_str, type_str)

    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      case @type_str do
        "https" -> "alternera-pill-green"
        "http2" -> "alternera-pill-blue"
        "http" -> "alternera-pill-gray"
        "websocket" -> "alternera-pill-purple"
        "passthrough" -> "alternera-pill-amber"
        _ -> "alternera-pill-gray"
      end
    ]}>
      {String.upcase(@type_str)}
    </span>
    """
  end

  @doc """
  How the client reached the proxy itself (feature 029, secure ingress).

  Distinct from the TLS the proxy TERMINATES on a CONNECT tunnel: this says
  whether the client dialed the proxy over TLS from the first byte, and
  whether it proved an identity with a client certificate while doing so.

  Always renders a value, including `plain`. An empty cell reads as missing
  data rather than as "this connection was cleartext", which is the one thing
  an operator most needs not to misread.
  """
  attr :tls_to_proxy, :any, default: nil
  attr :client_cert_fingerprint, :any, default: nil

  def proxy_leg_badge(assigns) do
    assigns =
      assign(assigns, :leg, proxy_leg(assigns.tls_to_proxy, assigns.client_cert_fingerprint))

    ~H"""
    <span
      class={["inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium", @leg.class]}
      title={@leg.title}
    >
      {@leg.label}
    </span>
    """
  end

  defp proxy_leg(tls_to_proxy, fingerprint) do
    cond do
      tls_to_proxy && fingerprint ->
        %{
          label: "mTLS",
          class: "alternera-pill-green",
          title: "Client connected to the proxy over TLS with a client certificate"
        }

      tls_to_proxy ->
        %{
          label: "TLS",
          class: "alternera-pill-blue",
          title: "Client connected to the proxy over TLS"
        }

      true ->
        # Deliberately muted: this is the ordinary case and should not compete
        # with the two that carry news. The title spells out the CONNECT
        # nuance — an HTTPS row can be "plain" here, because its TLS rode
        # inside a tunnel the proxy terminated rather than reaching the
        # proxy's own port encrypted.
        %{
          label: "plain",
          class: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300",
          title:
            "Client connected to the proxy in cleartext — any TLS was tunneled " <>
              "through CONNECT and terminated by the proxy"
        }
    end
  end

  attr :type, :any, required: true

  def pool_type_badge(assigns) do
    type_str = to_string(assigns.type)
    assigns = assign(assigns, :type_str, type_str)

    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      case @type_str do
        "http2" -> "alternera-pill-blue"
        "http1" -> "alternera-pill-gray"
        _ -> "alternera-pill-gray"
      end
    ]}>
      {String.upcase(@type_str)}
    </span>
    """
  end

  attr :connected_at, :any, required: true
  attr :disconnected_at, :any, default: nil
  attr :close_reason, :any, default: nil

  def connection_status_badge(assigns) do
    ~H"""
    <%= if @disconnected_at do %>
      <span class="alternera-pill alternera-pill-round alternera-pill-gray">
        Closed
      </span>
    <% else %>
      <span class="alternera-pill alternera-pill-round alternera-pill-green">
        <span class="w-1.5 h-1.5 mr-1.5 rounded-full bg-green-500 animate-pulse"></span> Active
      </span>
    <% end %>
    """
  end

  # --- Key exchange ---

  @doc """
  How a connection's key exchange stands, in a word and a colour-blind-safe
  colour (sky for post-quantum, orange for classical): see
  `Alternera.SSL.KeyExchange.kind/2` and `label/1`. Nothing for a connection
  without TLS, or one whose group was not recorded. `would_refuse` adds an
  amber **Would refuse** pill: the tenant's key exchange policy required
  post-quantum in report-only mode and this connection was not
  (`key_exchange_would_refuse`). Rendered inside stream rows, so the pill
  classes are written out rather than `<.alternera_badge>`.
  """
  attr :tls_version, :string, default: nil
  attr :key_exchange, :string, default: nil
  attr :would_refuse, :boolean, default: false

  def key_exchange_badge(assigns) do
    kind = KeyExchange.kind(assigns.tls_version, assigns.key_exchange)
    assigns = assign(assigns, kind: kind, label: KeyExchange.label(kind))

    ~H"""
    <span
      :if={@kind}
      class={[
        "alternera-pill",
        if(@kind == :post_quantum, do: "alternera-pill-sky", else: "alternera-pill-orange")
      ]}
      title={@key_exchange}
    >
      {@label}
    </span>
    <span
      :if={@would_refuse}
      class="alternera-pill alternera-pill-amber"
      title="The key exchange policy requires post-quantum in report-only mode: this connection would have been refused"
    >
      Would refuse
    </span>
    """
  end

  attr :conn, :map, required: true

  defp key_exchange_field(assigns) do
    ~H"""
    <.details_field
      :if={@conn[:key_exchange] || KeyExchange.kind(@conn.tls_version, nil) == :tls12}
      label="Key Exchange"
    >
      <span :if={@conn[:key_exchange]} class="text-sm font-mono text-gray-600 dark:text-gray-300">
        {@conn.key_exchange}
      </span>
      <.key_exchange_badge tls_version={@conn.tls_version} key_exchange={@conn[:key_exchange]} />
    </.details_field>
    <%!-- Outbound only: the groups the proxy's hello offered the upstream,
         best first, as the policy set them when the connection opened. --%>
    <.details_field :if={@conn[:key_exchange_offered] not in [nil, []]} label="Proxy Offered">
      <span class="text-sm font-mono text-gray-600 dark:text-gray-300 break-words">
        {Enum.join(@conn.key_exchange_offered, ", ")}
      </span>
    </.details_field>
    <%!-- What was recorded, not today's policy, which may have changed. --%>
    <.details_field
      :if={@conn[:key_exchange_would_refuse] == true}
      label="Policy"
      value="Would have been refused: the policy required post-quantum, in report-only mode"
    />
    """
  end

  defp client_offer_display(true), do: "Post-quantum"
  defp client_offer_display(false), do: "Classical only"

  # --- Duration with client-side timer ---

  attr :id, :any, required: true
  attr :connected_at, :any, required: true
  attr :disconnected_at, :any, default: nil

  defp connection_duration(assigns) do
    ~H"""
    <%= if @disconnected_at do %>
      {format_duration(@connected_at, @disconnected_at)}
    <% else %>
      <span
        id={"conn-timer-#{@id}"}
        phx-hook="ConnectionTimer"
        data-connected-at={DateTime.to_iso8601(@connected_at)}
        class="font-mono text-xs text-yellow-700 dark:text-yellow-400 italic"
      >
        ~0s
      </span>
    <% end %>
    """
  end

  # --- Helpers ---

  defp format_duration(connected_at, disconnected_at),
    do: format_ms(DateTime.diff(disconnected_at, connected_at, :millisecond))

  defp session_resumption_display(true), do: "Resumed (abbreviated handshake)"
  defp session_resumption_display(false), do: "Full handshake"

  defp h2_connection?(conn) do
    to_string(conn[:connection_type] || "") == "http2" or conn[:alpn_protocol] == "h2"
  end

  # Close reasons that mean the client ALPN-negotiated h2 but never actually
  # spoke HTTP/2 — no connection preface, therefore no client SETTINGS frame.
  # For these, any SETTINGS-derived value is genuinely unknown, not "default".
  @preface_never_established ~w(
    h2_preface_timeout closed_before_preface invalid_h2_preface h2_preface_error
  )

  defp h2_session_established?(conn) do
    to_string(conn[:close_reason] || "") not in @preface_never_established
  end

  # "Client Max Streams" rendering:
  #   * a value the client advertised → the number
  #   * H2 session established but value omitted → RFC 9113 §6.5.2 "unlimited"
  #   * no H2 session (preface never arrived) → unknown, not a SETTINGS claim
  defp client_max_streams_display(conn) do
    cond do
      conn[:client_max_concurrent_streams] ->
        to_string(conn.client_max_concurrent_streams)

      h2_session_established?(conn) ->
        "Not advertised (unlimited)"

      true ->
        "— (no HTTP/2 session)"
    end
  end

  # "14 (budget: 12, no_capacity: 2)" — count plus per-reason breakdown of
  # streams this connection had refused with RST_STREAM(REFUSED_STREAM).
  # Nil-safe because live :inbound_open broadcast payloads don't carry the
  # counter fields.
  defp format_streams_refused(conn) do
    count = to_string(conn[:streams_refused_count] || 0)

    breakdown =
      (conn[:streams_refused_reasons] || %{})
      |> Enum.sort_by(fn {_reason, n} -> -n end)
      |> Enum.map_join(", ", fn {reason, n} -> "#{reason}: #{n}" end)

    if breakdown == "", do: count, else: "#{count} (#{breakdown})"
  end

  defp format_close_reason(nil), do: "-"

  defp format_close_reason(reason) when is_atom(reason),
    do: reason |> to_string() |> format_close_reason()

  defp format_close_reason(reason) when is_binary(reason) do
    reason |> String.replace("_", " ") |> String.capitalize()
  end
end
