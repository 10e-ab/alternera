defmodule Alternera.Mcp.ObservabilityTools do
  @moduledoc """
  MCP tools for observability: WebSocket sessions/messages, pipeline executions,
  certificate errors, passthrough stats, connections, and notifications.

  All traffic queries enforce bounded queries via QueryGuards.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Accounts.Notification
  alias Alternera.DataMasker
  alias Alternera.MaskedSearch
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.QueryGuards
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.CertificateError
  alias Alternera.Proxy.InboundConnection
  alias Alternera.Proxy.OutboundConnection
  alias Alternera.Proxy.PassthroughStats
  alias Alternera.Proxy.WebSocketMessage
  alias Alternera.Proxy.WebSocketSession
  require Ash.Expr
  require Ash.Query
  require Logger

  json_api do
    type "observability-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/pipeline-executions", :search_pipeline_executions
    end
  end

  actions do
    # --- WebSocket ---

    action :search_websocket_sessions, :map do
      description """
      Search WebSocket sessions for the current tenant.

      REQUIRED: Either session_id, date range (date_from/date_to), or hours must be provided.

      Use recording_stopped/recording_stopped_reason (recorder died mid-session) and
      recording_skipped_min (oversized messages skipped) to find sessions with a
      recording gap. The two signals are independent — a session can have either,
      both, or neither. Forwarding is unaffected by a gap, so it is otherwise invisible.
      """

      argument :session_id, :string, description: "Filter by specific session ID"
      argument :status, :string, description: "Filter by status (connecting, connected, closed)"
      argument :upstream_host, :string, description: "Filter by upstream hostname"

      argument :url, :string,
        description: "Filter by URL content (case-insensitive, supports | for OR)"

      argument :recording_stopped, :boolean,
        description:
          "Filter by whether per-frame recording stopped early (true = the recorder died mid-session). false only means it ran to the end — such a session can still have a gap from skipped frames, so check recording_skipped_min too"

      argument :recording_stopped_reason, :string,
        description:
          "Filter by why frame recording stopped, e.g. pmd_inflate_error or malformed_frame (case-insensitive, supports | for OR)"

      argument :recording_skipped_min, :integer do
        description "Minimum number of oversized messages the frame recorder skipped (1 = any skipped, i.e. the session has a recording gap)"
        constraints min: 1
      end

      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:session_id]) do
          try do
            {actor, tenant_id, opts} = extract_context(context)
            scope = MaskingAccess.scope(actor, tenant_id)

            import Ash.Query

            query =
              WebSocketSession
              |> filter(tenant_id == ^tenant_id)
              |> sort(id: :desc)
              |> limit(input.arguments[:limit] || 100)

            query = apply_id_filter(query, :session_id, input.arguments[:session_id])
            query = apply_string_filter(query, :status, input.arguments[:status])
            query = apply_string_filter(query, :upstream_host, input.arguments[:upstream_host])
            query = apply_upstream_url_filter(query, input.arguments[:url], scope)

            query =
              apply_contains_filter(
                query,
                :recording_stopped_reason,
                input.arguments[:recording_stopped_reason]
              )

            query =
              case input.arguments[:recording_stopped] do
                nil -> query
                true -> filter(query, not is_nil(recording_stopped_reason))
                false -> filter(query, is_nil(recording_stopped_reason))
              end

            query =
              apply_min_filter(
                query,
                :messages_recording_skipped,
                input.arguments[:recording_skipped_min]
              )

            # A non-zero count is what arms the scan cap (QueryGuards.apply_scan_cap/5
            # matches on `filter_count > 0` and ignores the magnitude), so every
            # column filter must be listed — `recording_stopped: false` included.
            filter_count =
              count_active_filters(input.arguments, [
                :status,
                :upstream_host,
                :url,
                :recording_stopped,
                :recording_stopped_reason,
                :recording_skipped_min
              ])

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1, tenant_id: tenant_id)

            {from_date, to_date} =
              QueryGuards.apply_scan_cap(
                from_date,
                to_date,
                tenant_id,
                "websocket_sessions",
                filter_count
              )

            query = apply_date_range(query, from_date, to_date)

            case Ash.read(query, opts) do
              {:ok, sessions} ->
                {:ok,
                 %{
                   sessions: Enum.map(sessions, &format_ws_session(&1, scope)),
                   count: length(sessions)
                 }}

              {:error, error} ->
                Logger.error("Failed to search WS sessions: #{inspect(error)}")
                {:error, "Failed to search WebSocket sessions: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_websocket_sessions: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    action :search_websocket_messages, :map do
      description """
      Search WebSocket messages for the current tenant.

      REQUIRED: Either id, date range (date_from/date_to), or hours must be provided.
      Optional: filter by session_id, direction, message_type.
      """

      argument :id, :string, description: "Filter by specific message ID"
      argument :session_id, :string, description: "Filter by session ID"

      argument :direction, :string,
        description: "Filter by direction (client_to_server, server_to_client)"

      argument :message_type, :string,
        description: "Filter by type (text, binary, close, ping, pong)"

      argument :payload, :string,
        description:
          "Filter by payload content: matches the stored text or the payload preview, so a binary message's preview is searched too (case-insensitive, supports | for OR)"

      argument :size_min, :integer, description: "Minimum payload size in bytes"
      argument :size_max, :integer, description: "Maximum payload size in bytes"
      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:id, :session_id]) do
          try do
            {actor, tenant_id, opts} = extract_context(context)
            scope = MaskingAccess.scope(actor, tenant_id)

            import Ash.Query

            query =
              WebSocketMessage
              |> filter(tenant_id == ^tenant_id)
              |> sort(id: :desc)
              |> limit(input.arguments[:limit] || 100)

            query = apply_id_filter(query, :id, input.arguments[:id])
            query = apply_id_filter(query, :session_id, input.arguments[:session_id])
            query = apply_string_filter(query, :direction, input.arguments[:direction])
            query = apply_string_filter(query, :message_type, input.arguments[:message_type])
            # A binary message carries only a preview, so the term is looked
            # for in both columns, as the Search page does.
            query = apply_payload_filter(query, input.arguments[:payload], scope)
            query = apply_min_filter(query, :payload_size, input.arguments[:size_min])
            query = apply_max_filter(query, :payload_size, input.arguments[:size_max])

            filter_count =
              count_active_filters(input.arguments, [
                :direction,
                :message_type,
                :payload,
                :size_min,
                :size_max
              ])

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1,
                tenant_id: tenant_id,
                primary_key: :id
              )

            {from_date, to_date} =
              QueryGuards.apply_scan_cap(
                from_date,
                to_date,
                tenant_id,
                "websocket_messages",
                filter_count
              )

            query = apply_date_range(query, from_date, to_date)

            case Ash.read(query, opts) do
              {:ok, msgs} ->
                {:ok,
                 %{messages: Enum.map(msgs, &format_ws_message(&1, scope)), count: length(msgs)}}

              {:error, error} ->
                Logger.error("Failed to search WS messages: #{inspect(error)}")
                {:error, "Failed to search WebSocket messages: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_websocket_messages: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    # --- Pipeline Executions ---

    action :search_pipeline_executions, :map do
      description """
      Search pipeline execution history for the current tenant.

      REQUIRED: Either execution_id, pipeline_id, date range, or hours.
      """

      argument :execution_id, :string, description: "Filter by specific execution ID"
      argument :pipeline_id, :string, description: "Filter by pipeline ID"
      argument :success, :boolean, description: "Filter by success status"

      argument :method, :string,
        description: "Filter by HTTP method (case-insensitive, supports | for OR)"

      argument :url, :string,
        description: "Filter by original URL (case-insensitive, supports | for OR)"

      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <-
               QueryGuards.validate_bounded_query(input.arguments, [:execution_id, :pipeline_id]) do
          try do
            {actor, tenant_id, opts} = extract_context(context)
            scope = MaskingAccess.scope(actor, tenant_id)

            import Ash.Query

            query =
              Alternera.Pipelines.PipelineExecution
              |> filter(tenant_id == ^tenant_id)
              |> sort(id: :desc)
              |> limit(input.arguments[:limit] || 100)

            query = apply_id_filter(query, :id, input.arguments[:execution_id])
            query = apply_id_filter(query, :pipeline_id, input.arguments[:pipeline_id])
            query = apply_contains_filter(query, :method, input.arguments[:method])
            # Matched as the row shows it: the values of masked query
            # parameters blanked (`MaskExecutionUrls` masks the URL the
            # answer carries), or the filter confirms them guess by guess.
            query = apply_url_filter(query, :original_url, input.arguments[:url], scope)

            query =
              case input.arguments[:success] do
                nil -> query
                val -> filter query, success == ^val
              end

            filter_count = count_active_filters(input.arguments, [:method, :url, :success])

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1,
                tenant_id: tenant_id,
                primary_key: :execution_id
              )

            {from_date, to_date} =
              QueryGuards.apply_scan_cap(
                from_date,
                to_date,
                tenant_id,
                "pipeline_executions",
                filter_count
              )

            query = apply_date_range(query, from_date, to_date)

            case Ash.read(query, opts) do
              {:ok, execs} ->
                {:ok,
                 %{
                   executions:
                     Enum.map(execs, fn e ->
                       %{
                         id: e.id,
                         pipeline_id: e.pipeline_id,
                         exchange_id: e.exchange_id,
                         request_id: e.request_id,
                         method: e.method,
                         original_url: e.original_url,
                         transformed_url: e.transformed_url,
                         success: e.success,
                         execution_time_us: e.execution_time_us,
                         reductions: e.reductions,
                         outside_us: e.outside_us,
                         outside: e.outside_kinds,
                         error_message: e.error_message,
                         inserted_at: e.inserted_at
                       }
                     end),
                   count: length(execs)
                 }}

              {:error, error} ->
                Logger.error("Failed to search pipeline executions: #{inspect(error)}")
                {:error, "Failed to search pipeline executions: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_pipeline_executions: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    # --- Certificate Errors ---

    action :search_certificate_errors, :map do
      description """
      Search SSL/TLS certificate errors for the current tenant.

      REQUIRED: Either error_id, date range, or hours.
      """

      argument :error_id, :string, description: "Filter by specific error ID"

      argument :host, :string,
        description: "Filter by hostname (case-insensitive, supports | for OR)"

      argument :error_type, :string, description: "Filter by error type"

      argument :direction, :string,
        description: "Filter by direction (upstream, client_handshake)"

      argument :message, :string,
        description: "Filter by error message content (case-insensitive, supports | for OR)"

      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:error_id]) do
          try do
            {_actor, tenant_id, opts} = extract_context(context)

            import Ash.Query

            query =
              CertificateError
              |> filter(tenant_id == ^tenant_id)
              |> sort(id: :desc)
              |> limit(input.arguments[:limit] || 100)

            query = apply_id_filter(query, :id, input.arguments[:error_id])
            query = apply_contains_filter(query, :host, input.arguments[:host])
            query = apply_contains_filter(query, :error_message, input.arguments[:message])

            query = apply_atom_filter(query, :error_type, input.arguments[:error_type])
            query = apply_atom_filter(query, :error_direction, input.arguments[:direction])

            filter_count =
              count_active_filters(input.arguments, [:host, :message, :error_type, :direction])

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1,
                tenant_id: tenant_id,
                primary_key: :error_id
              )

            {from_date, to_date} =
              QueryGuards.apply_scan_cap(
                from_date,
                to_date,
                tenant_id,
                "certificate_errors",
                filter_count
              )

            query = apply_date_range(query, from_date, to_date)

            case Ash.read(query, opts) do
              {:ok, errors} ->
                {:ok,
                 %{
                   certificate_errors: Enum.map(errors, &format_certificate_error/1),
                   count: length(errors)
                 }}

              {:error, error} ->
                Logger.error("Failed to search cert errors: #{inspect(error)}")
                {:error, "Failed to search certificate errors: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_certificate_errors: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    # --- Passthrough Stats ---

    action :get_passthrough_stats, :map do
      description """
      Get passthrough traffic statistics by host for the current tenant.

      REQUIRED: date range (date_from/date_to) or hours.
      """

      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :host, :string,
        description: "Filter by hostname (case-insensitive, supports | for OR)"

      argument :protocol, :string, description: "Filter by protocol (https, http, fallback)"

      argument :sort_by, :atom do
        description "Sort by: last_request_at, total_traffic, host_name, request_count"
        default :last_request_at
        constraints one_of: [:last_request_at, :total_traffic, :host_name, :request_count]
      end

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, []) do
          try do
            {_actor, tenant_id, opts} = extract_context(context)

            import Ash.Query

            sort_field =
              case input.arguments[:sort_by] do
                :total_traffic -> :bytes_sent
                :host_name -> :host
                :request_count -> :request_count
                _ -> :last_request_at
              end

            query =
              PassthroughStats
              |> filter(tenant_id == ^tenant_id)
              |> sort([{sort_field, :desc}])
              |> limit(input.arguments[:limit] || 100)

            query = apply_contains_filter(query, :host, input.arguments[:host])

            query =
              case input.arguments[:protocol] do
                nil -> query
                "" -> query
                "https" -> Ash.Query.do_filter(query, stats_type: :https_passthrough)
                "http" -> Ash.Query.do_filter(query, stats_type: :http_passthrough)
                "fallback" -> Ash.Query.do_filter(query, stats_type: :https_fallback)
                _ -> query
              end

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1, tenant_id: tenant_id)

            query =
              if from_date do
                # An id FLOOR is what prunes this table's `RANGE (id)`
                # sub-partitions; `period_start` alone satisfies
                # `RequireTimeRange` but still reads all of them. A row is
                # written at or after the period it covers, so the floor never
                # hides a row inside the window.
                query
                |> filter(id >= ^UUIDv7.from_datetime(from_date))
                |> filter(period_start >= ^from_date)
              else
                query
              end

            query =
              if to_date do
                filter query, period_end <= ^to_date
              else
                query
              end

            case Ash.read(query, opts) do
              {:ok, stats} ->
                {:ok,
                 %{
                   stats:
                     Enum.map(stats, fn s ->
                       %{
                         id: s.id,
                         host: s.host,
                         stats_type: safe_to_string(s.stats_type),
                         aggregation_level: safe_to_string(s.aggregation_level),
                         period_start: s.period_start,
                         period_end: s.period_end,
                         connection_count: s.connection_count,
                         request_count: s.request_count,
                         bytes_sent: s.bytes_sent,
                         bytes_received: s.bytes_received,
                         avg_response_time_us: s.avg_response_time_us,
                         status_codes: s.status_codes,
                         last_request_at: s.last_request_at
                       }
                     end),
                   count: length(stats)
                 }}

              {:error, error} ->
                Logger.error("Failed to get passthrough stats: #{inspect(error)}")
                {:error, "Failed to get passthrough stats: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in get_passthrough_stats: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    # --- Connections ---

    action :search_inbound_connections, :map do
      description """
      Search inbound connections for the current tenant.

      REQUIRED: Either connection_id, date range, or hours.
      """

      argument :connection_id, :string, description: "Filter by connection ID"

      argument :connection_type, :string,
        description: "Filter by type (http, https, http2, websocket, passthrough)"

      argument :client_ip, :string, description: "Filter by client IP"

      argument :host, :string,
        description: "Filter by target host (case-insensitive, supports | for OR)"

      argument :status, :string,
        description: "Filter by status: active (connected, no disconnected_at) or closed"

      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:connection_id]) do
          try do
            {_actor, tenant_id, opts} = extract_context(context)

            import Ash.Query

            query =
              InboundConnection
              |> filter(tenant_id == ^tenant_id)
              |> sort(id: :desc)
              |> limit(input.arguments[:limit] || 100)

            query = apply_id_filter(query, :id, input.arguments[:connection_id])
            query = apply_string_filter(query, :client_ip, input.arguments[:client_ip])
            query = apply_contains_filter(query, :target_host, input.arguments[:host])
            query = apply_connection_status_filter(query, input.arguments[:status])
            query = apply_atom_filter(query, :connection_type, input.arguments[:connection_type])

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1,
                tenant_id: tenant_id,
                primary_key: :connection_id
              )

            query = apply_date_range(query, from_date, to_date)

            case Ash.read(query, opts) do
              {:ok, conns} ->
                {:ok,
                 %{
                   connections: Enum.map(conns, &format_inbound_connection/1),
                   count: length(conns)
                 }}

              {:error, error} ->
                Logger.error("Failed to search inbound connections: #{inspect(error)}")
                {:error, "Failed to search connections: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_inbound_connections: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    action :search_outbound_connections, :map do
      description """
      Search outbound connections for the current tenant.

      REQUIRED: Either connection_id, date range, or hours.
      """

      argument :connection_id, :string, description: "Filter by connection ID"

      argument :host, :string,
        description: "Filter by upstream host (case-insensitive, supports | for OR)"

      argument :pool_type, :string, description: "Filter by pool type (http1, http2)"
      argument :connection_type, :string, description: "Filter by connection type (http, https)"

      argument :status, :string,
        description: "Filter by status: active (no disconnected_at) or closed"

      argument :date_from, :string, description: "From date (ISO 8601)"
      argument :date_to, :string, description: "To date (ISO 8601)"
      argument :hours, :integer, description: "Last N hours"

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:connection_id]) do
          try do
            {_actor, tenant_id, opts} = extract_context(context)

            import Ash.Query

            query =
              OutboundConnection
              |> filter(tenant_id == ^tenant_id)
              |> sort(id: :desc)
              |> limit(input.arguments[:limit] || 100)

            query = apply_id_filter(query, :id, input.arguments[:connection_id])
            query = apply_contains_filter(query, :host, input.arguments[:host])
            query = apply_connection_status_filter(query, input.arguments[:status])
            query = apply_atom_filter(query, :pool_type, input.arguments[:pool_type])
            query = apply_atom_filter(query, :connection_type, input.arguments[:connection_type])

            {from_date, to_date} =
              QueryGuards.resolve_date_range(input.arguments, &parse_date/1,
                tenant_id: tenant_id,
                primary_key: :connection_id
              )

            query = apply_date_range(query, from_date, to_date)

            case Ash.read(query, opts) do
              {:ok, conns} ->
                {:ok,
                 %{
                   connections: Enum.map(conns, &format_outbound_connection/1),
                   count: length(conns)
                 }}

              {:error, error} ->
                Logger.error("Failed to search outbound connections: #{inspect(error)}")
                {:error, "Failed to search connections: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_outbound_connections: #{Exception.message(error)}")
              {:error, "Error: #{Exception.message(error)}"}
          end
        end
      end
    end

    # --- Notifications ---

    action :list_notifications, :map do
      description "List pending (unacknowledged) notifications for the current tenant."

      argument :include_acknowledged, :boolean do
        description "Include acknowledged notifications (default: false)"
        default false
      end

      argument :limit, :integer do
        description "Max results"
        default 50
        constraints max: 500, min: 1
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            Notification
            |> filter(tenant_id == ^tenant_id)
            |> sort(inserted_at: :desc)
            |> limit(input.arguments[:limit] || 50)

          # "Pending" must mean the same thing here as in the UI: not
          # acknowledged AND not recovered. Filtering on `acknowledged` alone
          # returned conditions that had already cleared, so MCP and the
          # banner disagreed about what was live for the whole 30 days a
          # recovered row is kept as history.
          query =
            if input.arguments[:include_acknowledged] do
              query
            else
              filter query, acknowledged == false and is_nil(resolved_at)
            end

          case Ash.read(query, opts) do
            {:ok, notifs} ->
              {:ok,
               %{
                 notifications:
                   Enum.map(notifs, fn n ->
                     %{
                       id: n.id,
                       category: safe_to_string(n.category),
                       severity: safe_to_string(n.severity),
                       title: n.title,
                       message: n.message,
                       link: n.link,
                       acknowledged: n.acknowledged,
                       acknowledged_at: n.acknowledged_at,
                       resolved_at: n.resolved_at,
                       metadata: n.metadata,
                       inserted_at: n.inserted_at
                     }
                   end),
                 count: length(notifs)
               }}

            {:error, error} ->
              Logger.error("Failed to list notifications: #{inspect(error)}")
              {:error, "Failed to list notifications: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_notifications: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :acknowledge_notification, :map do
      description "Acknowledge a notification by ID."

      argument :notification_id, :string do
        description "UUID of the notification"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(Notification, input.arguments[:notification_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Notification not found"}

            {:ok, notification} ->
              # Credit a person only when there is one. An MCP call is
              # normally authenticated by an API key, whose actor is the
              # tenant — writing that id would point the user reference at a
              # row that is not a user.
              actor = Map.get(context, :actor)

              actor_id =
                if is_struct(actor, Alternera.Accounts.User), do: actor.id, else: nil

              # Only the actor: the `:acknowledge` action sets `acknowledged`
              # and `acknowledged_at` itself and accepts neither as input, so
              # passing them made every call fail with NoSuchInput.
              attrs = %{acknowledged_by_id: actor_id}

              case Ash.update(notification, attrs, Keyword.put(opts, :action, :acknowledge)) do
                {:ok, _updated} ->
                  # An acknowledgement here removes the banner in every open
                  # web session for this tenant. Without the broadcast those
                  # sessions kept showing a notification nobody could dismiss
                  # again until they reloaded the page.
                  SystemNotifications.broadcast_change(notification.tenant_id)

                  {:ok,
                   %{
                     acknowledged: true,
                     notification_id: input.arguments[:notification_id]
                   }}

                {:error, error} ->
                  Logger.error("Failed to acknowledge notification: #{inspect(error)}")
                  {:error, "Failed to acknowledge: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get notification: #{inspect(error)}")
              {:error, "Failed to get notification: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in acknowledge_notification: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :search_websocket_sessions,
             :search_websocket_messages,
             :search_pipeline_executions,
             :search_certificate_errors,
             :get_passthrough_stats,
             :search_inbound_connections,
             :search_outbound_connections,
             :list_notifications
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:acknowledge_notification]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Shared helpers

  defp extract_context(context) do
    actor = Map.get(context, :actor)
    tenant_id = context.tenant

    unless tenant_id do
      raise "Tenant context required"
    end

    {actor, tenant_id, [actor: actor, tenant: tenant_id, authorize?: false]}
  end

  defp get_opts(opts), do: Keyword.put(opts, :error?, false)

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil

  defp parse_date(str) do
    alias Alternera.Search.QueryBuilder

    case QueryBuilder.parse_datetime(str) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  defp apply_id_filter(query, _field, nil), do: query
  defp apply_id_filter(query, _field, ""), do: query

  defp apply_id_filter(query, field, value) do
    Ash.Query.do_filter(query, [{field, value}])
  end

  defp apply_string_filter(query, _field, nil), do: query
  defp apply_string_filter(query, _field, ""), do: query

  defp apply_string_filter(query, field, value) do
    Ash.Query.do_filter(query, [{field, value}])
  end

  # Case-insensitive text search with OR support (pipe delimiter) over the
  # inline text and the preview. The scan honours the tenant's masking like
  # the messages tab: masked spans are stripped from both columns before
  # matching (MaskedSearch), so the tool cannot confirm a value it would
  # return masked. A caller who reads unmasked (`scope` is `:unmasked`)
  # matches the stored columns.
  defp apply_payload_filter(query, nil, _scope), do: query
  defp apply_payload_filter(query, "", _scope), do: query

  defp apply_payload_filter(query, value, scope) do
    terms =
      value
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&escape_like/1)

    case terms do
      [] ->
        query

      [first | rest] ->
        cfg = MaskedSearch.config(scope)

        term_ilike = fn term ->
          pattern = "%#{term}%"

          Ash.Expr.expr(
            ^MaskedSearch.ash_body_ilike(cfg, Ash.Expr.ref(:payload_text), pattern) or
              ^MaskedSearch.ash_body_ilike(cfg, Ash.Expr.ref(:payload_preview), pattern)
          )
        end

        condition =
          Enum.reduce(rest, term_ilike.(first), fn term, acc ->
            Ash.Expr.expr(^acc or ^term_ilike.(term))
          end)

        Ash.Query.filter(query, ^condition)
    end
  end

  # The session URL is matched whole, query string included, so the values of
  # masked query params are blanked in it first (MaskedSearch.ash_url/2) —
  # otherwise the filter confirms a value the tool returns masked.
  defp apply_upstream_url_filter(query, value, scope),
    do: apply_url_filter(query, :upstream_url, value, scope)

  # A URL column matched with the values of the masked query parameters
  # blanked (`MaskedSearch.ash_url/2`) for a viewer who reads them masked.
  defp apply_url_filter(query, _column, nil, _scope), do: query
  defp apply_url_filter(query, _column, "", _scope), do: query

  defp apply_url_filter(query, column, value, scope) do
    terms =
      value
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&escape_like/1)

    case terms do
      [] ->
        query

      [first | rest] ->
        url = MaskedSearch.ash_url(MaskedSearch.config(scope), Ash.Expr.ref(column))

        condition =
          Enum.reduce(rest, Ash.Expr.expr(ilike(^url, ^"%#{first}%")), fn term, acc ->
            Ash.Expr.expr(^acc or ilike(^url, ^"%#{term}%"))
          end)

        Ash.Query.filter(query, ^condition)
    end
  end

  # Case-insensitive text search with OR support (pipe delimiter)
  defp apply_contains_filter(query, _field, nil), do: query
  defp apply_contains_filter(query, _field, ""), do: query

  defp apply_contains_filter(query, field, value) do
    terms =
      value
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&escape_like/1)

    case terms do
      [] ->
        query

      [single] ->
        Ash.Query.do_filter(query, [{field, [ilike: "%#{single}%"]}])

      multiple ->
        or_filters = Enum.map(multiple, fn term -> %{field => %{"ilike" => "%#{term}%"}} end)
        Ash.Query.do_filter(query, or: or_filters)
    end
  end

  defp escape_like(term) do
    term
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp apply_min_filter(query, _field, nil), do: query

  defp apply_min_filter(query, field, min) when is_integer(min) do
    Ash.Query.do_filter(query, [{field, [greater_than_or_equal: min]}])
  end

  defp apply_min_filter(query, _field, _), do: query

  defp apply_max_filter(query, _field, nil), do: query

  defp apply_max_filter(query, field, max) when is_integer(max) do
    Ash.Query.do_filter(query, [{field, [less_than_or_equal: max]}])
  end

  defp apply_max_filter(query, _field, _), do: query

  defp apply_connection_status_filter(query, nil), do: query
  defp apply_connection_status_filter(query, ""), do: query

  defp apply_connection_status_filter(query, "active") do
    import Ash.Query
    filter(query, is_nil(disconnected_at))
  end

  defp apply_connection_status_filter(query, "closed") do
    import Ash.Query
    filter(query, not is_nil(disconnected_at))
  end

  defp apply_connection_status_filter(query, _), do: query

  defp safe_to_existing_atom(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> nil
  end

  defp apply_atom_filter(query, _field, nil), do: query
  defp apply_atom_filter(query, _field, ""), do: query

  defp apply_atom_filter(query, field, str) do
    case safe_to_existing_atom(str) do
      nil ->
        Logger.warning("Unknown #{field} value: #{str}")
        query

      atom_val ->
        Ash.Query.do_filter(query, [{field, atom_val}])
    end
  end

  defp apply_date_range(query, nil, nil), do: query

  defp apply_date_range(query, from_date, to_date) do
    import Ash.Query

    query =
      if from_date do
        cutoff_id = UUIDv7.from_datetime(from_date)
        filter(query, id >= ^cutoff_id)
      else
        query
      end

    if to_date do
      cutoff_id = UUIDv7.from_datetime(to_date)
      filter(query, id <= ^cutoff_id)
    else
      query
    end
  end

  defp count_active_filters(arguments, filter_fields) do
    Enum.count(filter_fields, fn field ->
      val = arguments[field]
      val != nil and val != ""
    end)
  end

  defp safe_to_string(nil), do: nil
  defp safe_to_string(val) when is_atom(val), do: to_string(val)
  defp safe_to_string(val), do: val

  # Formatters. Public (undocumented) so `SavedSearchTools.run_saved_search`
  # returns exactly the shapes the search tools do.

  @doc false
  def format_certificate_error(e) do
    %{
      id: e.id,
      host: e.host,
      port: e.port,
      error_direction: safe_to_string(e.error_direction),
      error_type: safe_to_string(e.error_type),
      error_message: e.error_message,
      occurred_at: e.occurred_at,
      inserted_at: e.inserted_at
    }
  end

  @doc false
  def format_ws_session(s, scope) do
    %{
      id: s.id,
      session_id: s.session_id,
      client_ip: s.client_ip,
      # Masked query-param values replaced, as for an exchange's URL.
      upstream_url: DataMasker.mask_url_query(s.upstream_url, scope),
      upstream_host: s.upstream_host,
      protocol: s.protocol,
      status: s.status,
      connected_at: s.connected_at,
      disconnected_at: s.disconnected_at,
      messages_sent: s.messages_sent,
      messages_received: s.messages_received,
      bytes_sent: s.bytes_sent,
      bytes_received: s.bytes_received,
      close_code: s.close_code,
      close_reason: s.close_reason,
      recording_stopped_reason: s.recording_stopped_reason,
      messages_recording_skipped: s.messages_recording_skipped
    }
  end

  @doc false
  def format_ws_message(m, scope) do
    %{
      id: m.id,
      session_id: m.session_id,
      direction: m.direction,
      message_type: m.message_type,
      payload_size: m.payload_size,
      # Display-time masking, as the messages tab applies it — the stored
      # preview is redacted, never masked.
      payload_preview: DataMasker.mask_body(m.payload_preview, scope),
      is_masked: m.is_masked,
      is_compressed: m.is_compressed,
      sequence_number: m.sequence_number,
      timestamp: m.timestamp
    }
  end

  @doc false
  def format_inbound_connection(c) do
    %{
      id: c.id,
      connection_id: c.connection_id,
      connection_type: safe_to_string(c.connection_type),
      client_ip: c.client_ip,
      target_host: c.target_host,
      target_port: c.target_port,
      tls_version: c.tls_version,
      alpn_protocol: c.alpn_protocol,
      sni_hostname: c.sni_hostname,
      connected_at: c.connected_at,
      disconnected_at: c.disconnected_at,
      close_reason: safe_to_string(c.close_reason),
      handshake_duration_us: c.handshake_duration_us,
      total_request_count: c.total_request_count,
      bytes_sent: c.bytes_sent,
      bytes_received: c.bytes_received,
      streams_refused_count: c.streams_refused_count,
      streams_refused_reasons: c.streams_refused_reasons
    }
  end

  @doc false
  def format_outbound_connection(c) do
    %{
      id: c.id,
      pool_type: safe_to_string(c.pool_type),
      host: c.host,
      port: c.port,
      connection_type: safe_to_string(c.connection_type),
      tls_version: c.tls_version,
      alpn_protocol: c.alpn_protocol,
      connected_at: c.connected_at,
      disconnected_at: c.disconnected_at,
      close_reason: safe_to_string(c.close_reason),
      handshake_duration_us: c.handshake_duration_us,
      max_concurrent_streams: c.max_concurrent_streams,
      total_request_count: c.total_request_count,
      bytes_sent: c.bytes_sent,
      bytes_received: c.bytes_received
    }
  end
end
