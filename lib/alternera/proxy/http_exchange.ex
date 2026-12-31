defmodule Alternera.Proxy.HttpExchange do
  @moduledoc """
  Represents a complete HTTP exchange (request and response) that passed through the proxy.
  Combines the data from both proxy_requests and proxy_responses tables into a single record.
  This resource is immutable - exchanges cannot be updated after creation.
  """

  use Ash.Resource,
    domain: Alternera.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "http_exchanges"
    repo Alternera.Repo

    custom_indexes do
      # Reverse-proxy exchanges are a minority slice of a large partitioned table;
      # a partial index confines the "direction filter" query (FR-025 monitor UI)
      # to that subset instead of scanning full partitions (inbound_connections
      # pattern, see :open_by_instance_idx below in that resource).
      index [:tenant_id, :direction],
        where: "direction = 'reverse'",
        name: "http_exchanges_reverse_direction_idx"

      # The calls a pipeline's Request steps made are a small slice of the
      # table; a partial index finds a parent's children (and the monitor's
      # "N calls" count) without reading the rows that have no parent.
      index [:tenant_id, :parent_exchange_id],
        where: "parent_exchange_id IS NOT NULL",
        name: "http_exchanges_parent_exchange_idx"

      # Only exchanges whose trace is not their own id carry one; a partial
      # index finds a trace's members without reading the rest.
      index [:tenant_id, :trace_id],
        where: "trace_id IS NOT NULL",
        name: "http_exchanges_trace_idx"

      # Only exchanges that carried the tenant's correlation header hold a
      # value; a partial index finds the ones that share it.
      index [:tenant_id, :correlation_id],
        where: "correlation_id IS NOT NULL",
        name: "http_exchanges_correlation_idx"

      # Only a simulation run's exchanges name one; a partial index finds a
      # run's exchanges without reading the rest.
      index [:tenant_id, :simulation_run_id],
        where: "simulation_run_id IS NOT NULL",
        name: "http_exchanges_simulation_run_idx"
    end
  end

  json_api do
    derive_filter? false
    derive_sort? false
    type "http_exchange"

    routes do
      base "/tenants/:tenant_id/http-exchanges"
      get :api_get
      # `derive_sort? false` above does not reach the route: ash_json_api reads
      # the resource option under the key `:derive_sort`, so it is set here too.
      index :api_read, derive_sort?: false
    end

    # Default fields to include in API responses
    default_fields [
      :id,
      :method,
      :url,
      :forwarded_url,
      :forwarded_host,
      :status_code,
      :answered_by,
      :upstream,
      :on_error,
      :parent_exchange_id,
      :trace_id,
      :effective_trace_id,
      :correlation_id,
      :simulation_run_id,
      :metadata,
      :request_headers,
      :response_headers,
      :query_params,
      :request_text_body,
      :response_text_body,
      :request_content_type,
      :response_content_type,
      :request_body_size,
      :response_body_size,
      :response_time_us,
      :first_byte_response_time_us,
      :request_body_received_us,
      :termination,
      :termination_phase,
      :termination_reason,
      :response_delivered_bytes,
      :response_advertised_bytes,
      :requested_at,
      :responded_at,
      :client_ip,
      :user_agent,
      :client_protocol,
      :upstream_protocol,
      :http2_stream_id,
      :http2_multiplexed,
      :retry_count,
      :pipelines_applied,
      :applied_pipeline_ids,
      :applied_pipeline_revisions,
      :request_storage_type,
      :response_storage_type,
      :request_is_truncated,
      :response_is_truncated,
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      :direction,
      :reverse_site_id,
      :created_at
    ]
  end

  actions do
    defaults [:read, :destroy]

    read :api_get do
      description "One HTTP exchange, masked for a client who may not see recorded values unmasked."

      # The real JSON:API get route always filters on `id` before this
      # preparation runs (AshJsonApi builds that filter from the path param),
      # so this is a no-op there; it only guards a hypothetical direct call
      # with no filter — see Alternera.Proxy.Preparations.RequireTimeRange.
      prepare Alternera.Proxy.Preparations.DefaultTrafficWindow
      prepare Alternera.Proxy.Preparations.MaskApiResults
    end

    create :create do
      primary? true

      accept [
        # Request fields
        :method,
        :url,
        :request_headers,
        :query_params,
        :request_text_body,
        :request_binary_body,
        :request_body_file_path,
        :request_content_type,
        :request_body_size,
        :request_storage_type,
        :request_is_truncated,
        :request_body_decompressed,
        :original_request,
        :dropped_request_headers,
        :original_response,
        :forwarded_url,
        :forwarded_host,
        :client_ip,
        :requested_at,
        :auth_method,
        :auth_ip,
        :client_ref,
        :client_name,
        :usage_plan_id,
        # Response fields
        :status_code,
        :answered_by,
        :upstream,
        :on_error,
        :parent_exchange_id,
        :trace_id,
        :correlation_id,
        :simulation_run_id,
        # What happened to the exchange (`Proxy.ExchangeMetadata`)
        :metadata,
        :response_headers,
        :response_text_body,
        :response_binary_body,
        :response_body_file_path,
        :response_content_type,
        :response_body_size,
        :response_storage_type,
        :response_is_truncated,
        :response_body_decompressed,
        :response_time_us,
        :first_byte_response_time_us,
        :request_body_received_us,
        :termination,
        :termination_phase,
        :termination_reason,
        :response_delivered_bytes,
        :response_advertised_bytes,
        :retry_count,
        :responded_at,
        # Pipelines tracking
        :applied_pipeline_ids,
        :applied_pipeline_revisions,
        :compiled_pipelines_version,
        :pipeline_evaluation_time_us,
        :pipeline_evaluation_mode,
        :test_matching_time_us,
        :test_matching_mode,
        # Mock/Test tracking
        :executed_test_id,
        :test_execution_id,
        :test_assertion_failed,
        # Multitenancy fields
        :tenant_id,
        :client_id,
        # Protocol fields
        :client_protocol,
        :upstream_protocol,
        :protocol_negotiated,
        :alpn_protocol,
        :http2_stream_id,
        :http2_multiplexed,
        # Connection tracking
        :inbound_connection_id,
        :outbound_connection_id,
        # Traffic direction (feature 026: reverse-proxy support)
        :direction,
        :reverse_site_id,
        :environment_id,
        # Trailing headers
        :request_trailing_headers,
        :response_trailing_headers
      ]
    end

    read :api_read do
      description "Paginated API read for HTTP exchanges with advanced filtering"

      # `required?: true` (the Ash default) is load-bearing, not decoration:
      # with `required?: false` a request that names no page — or names one
      # with a parameter AshJsonApi does not recognise, `page[size]` being
      # the one people reach for first — is answered UNPAGINATED, and
      # `default_limit` never applies. The only remaining ceiling was
      # LimitDefaultDateRange's scan cap, so `GET /http-exchanges` returned
      # every exchange in the default 24h window: measured at 34,936 records
      # and 153 MB in 47s on a busy tenant, nearly all of it spent in the
      # JSON:API serializer.
      pagination offset?: true,
                 keyset?: true,
                 required?: true,
                 default_limit: 100,
                 max_page_size: 1000

      prepare Alternera.Proxy.Preparations.LimitDefaultDateRange

      argument :tenant_id, :uuid do
        allow_nil? false
        description "Tenant ID to search within"
      end

      argument :methods, {:array, :string} do
        description "Filter by HTTP methods (e.g., ['GET', 'POST'])"
      end

      argument :status, :string do
        description "Filter by status code or range (e.g., '200', '2xx', '4xx')"
      end

      argument :url_contains, :string do
        description "Filter by URL content, ignoring the query string (case-insensitive partial match)"
      end

      argument :query_params_contain, :string do
        description "Filter by query parameters content"
      end

      argument :headers_contain, :string do
        description "Filter by headers content (searches request and response headers, and the headers a reverse site dropped from the request)"
      end

      argument :body_contains, :string do
        description "Filter by body content (searches both request and response)"
      end

      argument :client_protocol, :string do
        description "Filter by client protocol (e.g., 'HTTP/1.1', 'HTTP/2')"
      end

      argument :parent_exchange_id, :uuid do
        description "Only the exchanges whose pipeline's Request step made them as calls of this exchange"
      end

      argument :trace_id, :string do
        description "Only the exchanges of this trace: 32 hex digits, a UUID or a whole traceparent"
      end

      argument :correlation_id, :string do
        description "Only the exchanges with this value of the tenant's correlation header, whole. Nothing matches while that header is masked for the caller."
      end

      argument :termination, :string do
        description "Filter by how the exchange ended (feature 038): 'completed' (no termination), " <>
                      "'client_aborted', 'upstream_aborted', 'proxy_refused', 'proxy_error', " <>
                      "'terminated' (any of the four), or a comma-separated list"
      end

      argument :termination_phase, :string do
        description "Filter non-delivered exchanges by the phase they ended in: " <>
                      "'request_body', 'awaiting_response_head' or 'response_body'"
      end

      argument :date_from, :string do
        description "Filter requests from this date (ISO 8601 format)"
      end

      argument :date_to, :string do
        description "Filter requests until this date (ISO 8601 format)"
      end

      argument :response_time_min, :integer do
        description "Minimum response time in milliseconds"
      end

      argument :response_time_max, :integer do
        description "Maximum response time in milliseconds"
      end

      argument :request_body_size, :string do
        description "Filter request body size (e.g., '>100KB', '<1MB')"
      end

      argument :response_body_size, :string do
        description "Filter response body size (e.g., '>100KB', '<1MB')"
      end

      # Filter by tenant at action level
      filter expr(tenant_id == ^arg(:tenant_id))

      prepare build(sort: [id: :desc])

      # Apply custom filters in preparation
      prepare __MODULE__.PrepareSearchFilters

      # JSON:API only: masks the response for a caller who may not see the
      # tenant's recorded values unmasked. The internal :search action below
      # stays raw for the web UI, which masks for display itself.
      prepare Alternera.Proxy.Preparations.MaskApiResults
    end

    read :search do
      description "Search HTTP exchanges with advanced filtering"

      pagination offset?: true,
                 keyset?: true,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare Alternera.Proxy.Preparations.LimitDefaultDateRange

      argument :tenant_id, :uuid do
        allow_nil? false
        description "Tenant ID to search within"
      end

      argument :methods, {:array, :string} do
        description "Filter by HTTP methods (e.g., ['GET', 'POST'])"
      end

      argument :status, :string do
        description "Filter by status code or range (e.g., '200', '2xx', '4xx')"
      end

      argument :url_contains, :string do
        description "Filter by URL content, ignoring the query string (case-insensitive partial match)"
      end

      argument :query_params_contain, :string do
        description "Filter by query parameters content"
      end

      argument :headers_contain, :string do
        description "Filter by headers content (searches request and response headers, and the headers a reverse site dropped from the request)"
      end

      argument :body_contains, :string do
        description "Filter by body content (searches both request and response)"
      end

      argument :client_protocol, :string do
        description "Filter by client protocol (e.g., 'HTTP/1.1', 'HTTP/2')"
      end

      argument :termination, :string do
        description "Filter by how the exchange ended (feature 038): 'completed' (no termination), " <>
                      "'client_aborted', 'upstream_aborted', 'proxy_refused', 'proxy_error', " <>
                      "'terminated' (any of the four), or a comma-separated list"
      end

      argument :termination_phase, :string do
        description "Filter non-delivered exchanges by the phase they ended in: " <>
                      "'request_body', 'awaiting_response_head' or 'response_body'"
      end

      argument :date_from, :string do
        description "Filter requests from this date (ISO 8601 format)"
      end

      argument :date_to, :string do
        description "Filter requests until this date (ISO 8601 format)"
      end

      argument :response_time_min, :integer do
        description "Minimum response time in milliseconds"
      end

      argument :response_time_max, :integer do
        description "Maximum response time in milliseconds"
      end

      argument :request_body_size, :string do
        description "Filter request body size (e.g., '>100KB', '<1MB')"
      end

      argument :response_body_size, :string do
        description "Filter response body size (e.g., '>100KB', '<1MB')"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      # Filter by tenant at action level
      filter expr(tenant_id == ^arg(:tenant_id))

      prepare build(sort: [id: :desc], limit: arg(:limit))

      # Apply custom filters in preparation
      prepare __MODULE__.PrepareSearchFilters
    end

    # No update action - exchanges are immutable
  end

  # Custom preparation for applying search filters
  defmodule PrepareSearchFilters do
    @moduledoc false
    use Ash.Resource.Preparation
    require Logger

    alias Alternera.MaskedSearch
    alias Alternera.MaskingAccess
    alias Alternera.Proxy.QueryFilters

    def prepare(query, _opts, context) do
      import Ash.Query

      # The header, query-param and body filters match the masked forms of
      # the columns while the tenant's allow_filter_on_masked_data is off,
      # as every other search does (MaskedSearch) — unless the caller may see
      # this tenant's recorded values unmasked (MaskingAccess), in which case
      # their search matches the stored values like everything else they read.
      # The response itself is masked by a separate preparation on :api_read,
      # not here.
      scope = MaskingAccess.scope(context.actor, get_argument(query, :tenant_id))
      masked = MaskedSearch.config(scope)

      query
      |> apply_method_filter(get_argument(query, :methods))
      |> apply_status_filter(get_argument(query, :status))
      |> apply_url_filter(get_argument(query, :url_contains))
      |> apply_query_params_filter(get_argument(query, :query_params_contain), masked)
      |> apply_headers_filter(get_argument(query, :headers_contain), masked)
      |> apply_body_filter(get_argument(query, :body_contains), masked)
      |> apply_client_protocol_filter(get_argument(query, :client_protocol))
      |> apply_parent_exchange_filter(get_argument(query, :parent_exchange_id))
      |> apply_trace_filter(get_argument(query, :trace_id))
      |> QueryFilters.apply_correlation_filter(get_argument(query, :correlation_id), masked)
      |> apply_termination_filter(get_argument(query, :termination))
      |> apply_termination_phase_filter(get_argument(query, :termination_phase))
      |> apply_date_range_filter(get_argument(query, :date_from), get_argument(query, :date_to))
      |> apply_response_time_filter(
        get_argument(query, :response_time_min),
        get_argument(query, :response_time_max)
      )
      |> apply_request_body_size_filter(get_argument(query, :request_body_size))
      |> apply_response_body_size_filter(get_argument(query, :response_body_size))
    end

    defp apply_parent_exchange_filter(query, nil), do: query

    defp apply_parent_exchange_filter(query, parent_exchange_id),
      do: QueryFilters.apply_parent_exchange_filter(query, parent_exchange_id)

    defp apply_trace_filter(query, nil), do: query

    defp apply_trace_filter(query, trace_id),
      do: QueryFilters.apply_trace_filter(query, trace_id)

    defp apply_method_filter(query, nil), do: query
    defp apply_method_filter(query, []), do: query

    defp apply_method_filter(query, methods) when is_list(methods) do
      import Ash.Query
      filter(query, method in ^methods)
    end

    defp apply_status_filter(query, nil), do: query
    defp apply_status_filter(query, ""), do: query
    defp apply_status_filter(query, "2xx"), do: filter_status_range(query, 200, 300)
    defp apply_status_filter(query, "3xx"), do: filter_status_range(query, 300, 400)
    defp apply_status_filter(query, "4xx"), do: filter_status_range(query, 400, 500)
    defp apply_status_filter(query, "5xx"), do: filter_status_range(query, 500, 600)

    defp apply_status_filter(query, status_filter) do
      import Ash.Query

      case Integer.parse(status_filter) do
        {code, ""} -> filter(query, status_code == ^code)
        _ -> query
      end
    end

    defp filter_status_range(query, min, max) do
      import Ash.Query
      filter(query, status_code >= ^min and status_code < ^max)
    end

    defp apply_url_filter(query, nil), do: query
    defp apply_url_filter(query, ""), do: query

    defp apply_url_filter(query, url_filter) do
      # Path only, and the same predicate the monitor and the search page use
      # — see `QueryFilters.apply_url_path_filter/3` for why the query string
      # is out of scope.
      QueryFilters.apply_url_path_filter(query, [url_filter], Ash.Expr.ref(:url))
    end

    defp apply_query_params_filter(query, nil, _masked), do: query
    defp apply_query_params_filter(query, "", _masked), do: query

    defp apply_query_params_filter(query, params_filter, masked) do
      pattern = "%#{String.downcase(params_filter)}%"

      Ash.Query.filter(
        query,
        ^MaskedSearch.ash_json_ilike(masked, Ash.Expr.ref(:query_params), :query_params, pattern)
      )
    end

    defp apply_headers_filter(query, nil, _masked), do: query
    defp apply_headers_filter(query, "", _masked), do: query

    defp apply_headers_filter(query, headers_filter, masked) do
      pattern = "%#{String.downcase(headers_filter)}%"
      req = MaskedSearch.ash_json_ilike(masked, Ash.Expr.ref(:request_headers), :headers, pattern)

      resp =
        MaskedSearch.ash_json_ilike(masked, Ash.Expr.ref(:response_headers), :headers, pattern)

      # The headers a reverse site dropped from the request were the
      # client's too: "who sent X-Original-URL" is a headers question.
      dropped =
        MaskedSearch.ash_json_ilike(
          masked,
          Ash.Expr.ref(:dropped_request_headers),
          :headers,
          pattern
        )

      Ash.Query.filter(query, ^req or ^resp or ^dropped)
    end

    defp apply_body_filter(query, nil, _masked), do: query
    defp apply_body_filter(query, "", _masked), do: query

    defp apply_body_filter(query, body_filter, masked) do
      pattern = "%#{body_filter}%"
      req = MaskedSearch.ash_body_ilike(masked, Ash.Expr.ref(:request_text_body), pattern)
      resp = MaskedSearch.ash_body_ilike(masked, Ash.Expr.ref(:response_text_body), pattern)

      Ash.Query.filter(query, ^req or ^resp)
    end

    defp apply_client_protocol_filter(query, nil), do: query
    defp apply_client_protocol_filter(query, ""), do: query

    defp apply_client_protocol_filter(query, protocol) do
      import Ash.Query
      filter(query, client_protocol == ^protocol)
    end

    # Feature 038. A NULL termination means the exchange completed — there is
    # no stored value for the normal case. "completed" selects those rows;
    # "terminated" is any of the four kinds.
    @terminations ~w(client_aborted upstream_aborted proxy_refused proxy_error)
    @phases ~w(request_body awaiting_response_head response_body)

    defp apply_termination_filter(query, nil), do: query
    defp apply_termination_filter(query, ""), do: query

    defp apply_termination_filter(query, value) when is_binary(value) do
      import Ash.Query

      values = value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

      cond do
        values == ["completed"] ->
          filter(query, is_nil(termination))

        values == ["terminated"] ->
          filter(query, not is_nil(termination))

        Enum.all?(values, &(&1 in @terminations)) ->
          atoms = Enum.map(values, &String.to_existing_atom/1)
          filter(query, termination in ^atoms)

        true ->
          Logger.warning("[HttpExchange] Ignoring unknown termination filter: #{inspect(value)}")
          query
      end
    end

    defp apply_termination_phase_filter(query, nil), do: query
    defp apply_termination_phase_filter(query, ""), do: query

    defp apply_termination_phase_filter(query, value) when value in @phases do
      import Ash.Query
      phase = String.to_existing_atom(value)
      filter(query, termination_phase == ^phase)
    end

    defp apply_termination_phase_filter(query, value) do
      Logger.warning(
        "[HttpExchange] Ignoring unknown termination_phase filter: #{inspect(value)}"
      )

      query
    end

    defp apply_date_range_filter(query, nil, nil), do: query

    defp apply_date_range_filter(query, date_from, date_to) do
      import Ash.Query
      alias Alternera.Partition.UUIDv7

      query =
        if date_from do
          case parse_datetime(date_from) do
            {:ok, from_dt} ->
              from_id = UUIDv7.from_datetime(from_dt)
              filter(query, id >= ^from_id)

            _ ->
              query
          end
        else
          query
        end

      if date_to do
        case parse_datetime(date_to) do
          {:ok, to_dt} ->
            # Round up to end of minute if seconds are 0 (input lacked seconds)
            to_dt = round_up_to_end_of_minute(to_dt)
            to_id = UUIDv7.upper_bound(to_dt)
            filter(query, id <= ^to_id)

          _ ->
            query
        end
      else
        query
      end
    end

    # Round up datetime to end of minute (59 seconds, 999999 microseconds)
    # Only if the input had no seconds (second == 0)
    defp round_up_to_end_of_minute(%DateTime{second: 0, microsecond: {0, _}} = dt) do
      %{dt | second: 59, microsecond: {999_999, 6}}
    end

    defp round_up_to_end_of_minute(dt), do: dt

    defp parse_datetime(""), do: {:error, :empty}

    defp parse_datetime(datetime_str) do
      case DateTime.from_iso8601(datetime_str) do
        {:ok, dt, _offset} ->
          {:ok, dt}

        {:error, _} ->
          case NaiveDateTime.from_iso8601(datetime_str) do
            {:ok, naive_dt} -> {:ok, DateTime.from_naive!(naive_dt, "Etc/UTC")}
            {:error, _} -> {:error, :invalid_format}
          end
      end
    end

    defp apply_response_time_filter(query, nil, nil), do: query

    defp apply_response_time_filter(query, min, max) do
      import Ash.Query

      # Filter arguments are in milliseconds (user-facing), convert to microseconds
      min_us = if min, do: min * 1000
      max_us = if max, do: max * 1000
      query = if min_us, do: filter(query, response_time_us >= ^min_us), else: query
      if max_us, do: filter(query, response_time_us <= ^max_us), else: query
    end

    defp apply_request_body_size_filter(query, nil), do: query
    defp apply_request_body_size_filter(query, ""), do: query

    defp apply_request_body_size_filter(query, size_filter) do
      case parse_body_size(size_filter) do
        {:ok, operator, size} ->
          import Ash.Query

          case operator do
            :gt -> filter(query, request_body_size > ^size)
            :lt -> filter(query, request_body_size < ^size)
            :eq -> filter(query, request_body_size == ^size)
          end

        _ ->
          query
      end
    end

    defp apply_response_body_size_filter(query, nil), do: query
    defp apply_response_body_size_filter(query, ""), do: query

    defp apply_response_body_size_filter(query, size_filter) do
      case parse_body_size(size_filter) do
        {:ok, operator, size} ->
          import Ash.Query

          case operator do
            :gt -> filter(query, response_body_size > ^size)
            :lt -> filter(query, response_body_size < ^size)
            :eq -> filter(query, response_body_size == ^size)
          end

        _ ->
          query
      end
    end

    @size_multipliers %{
      "B" => 1,
      "KB" => 1024,
      "MB" => 1024 * 1024,
      "GB" => 1024 * 1024 * 1024
    }

    defp parse_body_size(""), do: :error

    defp parse_body_size(size_str) do
      case Regex.run(~r/^([<>]?)(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?$/i, String.trim(size_str)) do
        [_, op, num_str, unit] -> parse_size_components(op, num_str, unit)
        _ -> :error
      end
    end

    defp parse_size_components(op, num_str, unit) do
      case Float.parse(num_str) do
        {num, _} ->
          multiplier = Map.get(@size_multipliers, String.upcase(unit || "B"), 1)
          {:ok, parse_size_operator(op), round(num * multiplier)}

        _ ->
          :error
      end
    end

    defp parse_size_operator(">"), do: :gt
    defp parse_size_operator("<"), do: :lt
    defp parse_size_operator(_), do: :eq
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (proxy recording, MCP tools)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything — licensed check
    # (`Alternera.Policies.SuperAdminCheck`), not the bare
    # `is_super_admin` flag: on an unlicensed installation nothing else
    # honours the flag, so this bypass firing on the flag alone let an
    # unlicensed "super admin" read and delete every tenant's traffic.
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Users with any role in the tenant can read exchanges
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Only the system creates exchanges (the recorder, bypass above). This
    # said so and then authorized everyone.
    policy action_type(:create) do
      forbid_if always()
    end

    # No membership role reaches `:admin`/`:owner` (the roles are
    # `:tenant_admin`/`:developer`/`:log_viewer` — see
    # `Alternera.Accounts.UserTenantMembership`), so this authorized
    # no one — only the super-admin bypass above ever deleted an exchange.
    # There is no user-facing destroy today (checked: no LiveView, JSON:API
    # route or MCP tool calls this action as a user); spelled out as an
    # explicit refusal rather than left as a condition that can never match,
    # so a future membership role rename can't accidentally make it true.
    policy action_type(:destroy) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See Alternera.Proxy.Errors.TimeRangeRequired.
    prepare Alternera.Proxy.Preparations.RequireTimeRange
    # The assistant never reads its own model calls (`AssistantTraffic`).
    prepare Alternera.Proxy.Preparations.HideAssistantTraffic
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  alias Alternera.Proxy.Streaming.Termination

  attributes do
    uuid_v7_primary_key :id

    # Request attributes
    attribute :method, :string do
      allow_nil? false
      description "HTTP method (GET, POST, etc.)"
    end

    attribute :url, :string do
      allow_nil? false
      description "Full URL of the request"
    end

    attribute :request_headers, :map do
      description "HTTP request headers as key-value pairs"
      default %{}
    end

    attribute :query_params, :map do
      description "URL query parameters as key-value pairs"
      default %{}
    end

    attribute :request_text_body, :string do
      description "Text-based request body content (for small text bodies)"
    end

    attribute :request_binary_body, :binary do
      description "Binary request body content (for small binary bodies)"
    end

    attribute :request_body_file_path, :string do
      description "Path to disk file containing large request body content"
    end

    attribute :request_content_type, :string do
      description "Content-Type of the request body"
    end

    attribute :request_body_size, :integer do
      description "Original size of the request body in bytes"
      default 0
    end

    attribute :request_storage_type, :atom do
      description "How the request body is stored: inline_text, inline_binary, file, or capture_failed (the bytes were lost to a storage failure — stored content is empty but the size is honest, so a lost body is distinguishable from a genuinely empty one; see docs/design/WS_RECORDER_DROP_RETHINK.md L1.5)"
      constraints one_of: [:inline_text, :inline_binary, :file, :capture_failed]
    end

    attribute :request_is_truncated, :boolean do
      description "Whether the request body was truncated due to size limits"
      default false
    end

    attribute :request_body_decompressed, :boolean do
      description "Whether the request body was decompressed before storage"
      default false
    end

    attribute :rewritten_bodies, :map do
      allow_nil? true

      description ~s{The bodies a pipeline's body transformation rewrote, decoded, keyed "request" / "response": size, content_type, storage_type (inline_text, inline_binary, file, not_kept or capture_failed) and text, base64 or file_path; truncated when only the start was kept (a large body for a host off save_large_payload_to_file_domains, or with reason over_size_limit or storage_full, or too_large_to_redact on rows stored before 2026-12-01; size is the whole body's); not_kept with one of those reasons on rows stored before 2026-10-15. Nil when no body was rewritten. The request_* / response_* body columns keep the bodies as the client and the upstream sent them.}
    end

    attribute :original_request, :map do
      allow_nil? true

      description ~s{The request head as the client sent it, when a pipeline changed it: "method", "url" and "headers" (redacted like request_headers). Nil when no pipeline changed the head; then request_headers, url and method are the original. The request_* columns record the head as forwarded.}
    end

    attribute :dropped_request_headers, :map do
      allow_nil? true

      description ~s{The forwarding headers a reverse site with forward_headers on dropped from the client's request before sign-in and the pipelines (X-Forwarded-* other than -For, -Proto and -Host, X-Original-URL, X-Original-Host, X-Rewrite-URL, and their _ and . spellings): lower-case name => value, redacted like request_headers. No pipeline and no upstream saw them, and neither request_headers nor original_request holds them. Nil when the site dropped none.}
    end

    attribute :original_response, :map do
      allow_nil? true

      description ~s{The response headers as the upstream sent them, when a pipeline's response step changed them: "headers" (redacted like response_headers). Nil when no step changed the response head; then response_headers is the original. The response_headers column records the head as the client got it.}
    end

    attribute :forwarded_url, :string do
      allow_nil? true

      description ~s{The URL the request was sent to (scheme, host, port, path and query), when a pipeline's request steps moved it away from the URL the client asked for. Nil when no pipeline changed the target, and for a mocked request, which is not forwarded. The url column keeps the client's URL.}
    end

    attribute :forwarded_host, :string do
      allow_nil? true

      description ~s{The Host header (HTTP/2: :authority) the request was sent with, when a pipeline changed the request's target or Host and the value sent is not the client's. Nil otherwise. The Host recorded in request_headers is the client's.}
    end

    # A pipeline's own answer (a Respond step, or On error answering a
    # failure) served in place of the upstream's, or in place of a request
    # to it. Mock-served rows keep their own flag and test id.
    attribute :answered_by, :string do
      allow_nil? true
      public? true

      description ~s{"pipeline" when a pipeline answered the exchange itself (a Respond step, or its On error answering a failure) instead of the upstream, or replaced the upstream's response; "cache" when a response cache answered with a stored response, the upstream not called; "mock" when a mock with answer_over_pipeline on answered in place of a pipeline's own answer (executed_test_id names it, the pipeline execution's replaced_answer_of the answer it replaced); nil otherwise. The pipeline execution says which pipeline and step.}
    end

    # What happened to the upstream on this exchange. Set by the recording
    # path; nil on rows recorded before the column.
    attribute :upstream, :string do
      allow_nil? true
      public? true

      description ~s{What happened to the upstream: "called" (it answered and its response went to the client), "not_called" (the exchange was answered without contacting it: a pipeline's Respond on the request, a pipeline failure answered by the proxy, a mock, or a refusal before the dial), "failed" (the upstream failed: unreachable, timed out, reset or closed; termination says how), "replaced" (it answered and a pipeline replaced its response). Nil on rows recorded before this column, and when the client or the proxy ended the exchange otherwise (termination says how).}
    end

    # Whether a pipeline's On error ran for this exchange.
    attribute :on_error, :string do
      allow_nil? true
      public? true

      description ~s{Whether a pipeline's On error ran for this exchange: "answered" (it answered the error), "ran" (it ran and did not answer, so the error stood); nil when no On error ran. The pipeline execution names the pipeline and its steps.}
    end

    # The call a Request step made to the forward side. Set only by the
    # recording path, from the ctx the step's call carries.
    attribute :parent_exchange_id, :uuid do
      allow_nil? true
      public? true

      description "The exchange whose pipeline's Request step made this call, or the request this one is a copy of, sent to the old platform of a migration."
    end

    attribute :trace_id, :uuid do
      allow_nil? true
      public? true

      description "The trace this exchange belongs to when it is not its own id: inherited from the exchange that caused it, given by an internal sender, or adopted from the client's traceparent. Nil means the exchange's own id is its trace (`Proxy.TraceContext.effective/1`)."
    end

    attribute :correlation_id, :string do
      allow_nil? true
      public? true
      constraints trim?: false, max_length: 200

      description "The value of the tenant's correlation header on this request, which ties an inbound request to the backend calls made for it (`Proxy.CorrelationHeader`). Nil when the tenant names no such header, the request had none or more than one, the value was over 200 bytes, or the header is redacted."
    end

    # No foreign key: rows are written in batches while the run goes, and a
    # deleted run leaves its recorded traffic readable.
    attribute :simulation_run_id, :uuid do
      allow_nil? true
      public? true

      description "The simulation run that sent this request, or whose request led to it. Nil for ordinary traffic. Simulated exchanges are left out of alerts, usage counts and the systems' call counts."
    end

    # What happened to the exchange, as the code that made it true recorded
    # it (`Proxy.ExchangeMetadata`, the vocabulary): the parts of the
    # exchange a pipeline step left a stamped secret reference in
    # (`secrets`), how its bodies went through the pipelines (`body`), and
    # whether a mock answered it or a spy watched it (`test_kind`). Only the
    # facts that were set are stored: `{}` for an exchange none of them
    # happened to, and for every row recorded before the column. Read it
    # through `ExchangeMetadata.get/2`.
    attribute :metadata, :map do
      allow_nil? false
      default %{}
      public? true

      description ~s{What happened to the exchange, by fact, only those that were set: "secrets", the parts a pipeline step left a secret reference in ("url", "request_headers", "request_body", "response_headers", "response_body", "variables"); "body", how its bodies went through the pipelines ("request_held", "request_streamed", "response_held", "response_streamed", "spooled"); "test_kind", "mock" when a mock answered it or "spy" when a spy watched it; "pipeline_time", when a pipeline applied, the microseconds spent matching ("match") and on the request and response phases ("request", "response"); "replay_of", the exchange a replay made from a pipeline's page repeats. An empty map when none was set, and on rows recorded before this field.}
    end

    attribute :client_ip, :string do
      description "IP address of the client making the request"
    end

    attribute :requested_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      description "Timestamp when the request was made"
    end

    attribute :auth_method, :string do
      allow_nil? true
      description "Authentication method used (ip, basic, both)"
    end

    attribute :auth_ip, :string do
      allow_nil? true
      description "IP address used for authentication if IP auth was used"
    end

    # Who the client was, as the usage plans count it (`Proxy.RecordedClient`):
    # kept on the row so per-client usage needs no join and survives the
    # client's rename or delete.
    attribute :client_ref, :string do
      allow_nil? true
      public? true

      description "The signed-in client's key, as usage plans count it: client:<client id>, or subject:<issuer id>:<subject> for a token subject mapped to no client. Null for an anonymous client"
    end

    attribute :client_name, :string do
      allow_nil? true
      public? true

      description "The client's name when the request was made: the client's display name, or the token subject of a request mapped to no client"
    end

    attribute :usage_plan_id, :uuid do
      allow_nil? true
      public? true
      description "The usage plan the client's rate and quota were counted against, if any"
    end

    # Client protocol attribute (browser/client to proxy)
    attribute :client_protocol, :string do
      default "HTTP/1.1"
      description "Protocol used by the client to connect to the proxy (HTTP/1.1 or HTTP/2)"
    end

    # Protocol attributes (proxy to upstream)
    attribute :upstream_protocol, :string do
      default "HTTP/1.1"

      description "HTTP protocol spoken on the proxy→upstream leg (HTTP/1.1 or HTTP/2); pairs with client_protocol (the inbound leg). Null when no upstream was contacted (mock-served exchanges)"
    end

    attribute :protocol_negotiated, :boolean do
      default false
      description "Whether the protocol was negotiated (e.g., via ALPN)"
    end

    attribute :alpn_protocol, :string do
      allow_nil? true
      description "The ALPN negotiated protocol (e.g., 'h2', 'http/1.1')"
    end

    attribute :http2_stream_id, :integer do
      allow_nil? true
      description "HTTP/2 stream identifier for multiplexed connections"
    end

    attribute :http2_multiplexed, :boolean do
      default false
      description "Whether HTTP/2 multiplexing was used for this exchange"
    end

    # Response attributes
    attribute :status_code, :integer do
      allow_nil? true
      description "HTTP status code (200, 404, etc.) or 0 for connection failures"
    end

    attribute :response_headers, :map do
      description "HTTP response headers as key-value pairs"
      default %{}
    end

    attribute :response_text_body, :string do
      description "Text-based response body content (for small text bodies)"
    end

    attribute :response_binary_body, :binary do
      description "Binary response body content (for small binary bodies)"
    end

    attribute :response_body_file_path, :string do
      description "Path to disk file containing large response body content"
    end

    attribute :response_content_type, :string do
      description "Content-Type of the response body"
    end

    attribute :response_body_size, :integer do
      description "Original size of the response body in bytes"
      default 0
    end

    attribute :response_storage_type, :atom do
      description "How the response body is stored: inline_text, inline_binary, file, or capture_failed (the bytes were lost to a storage failure — stored content is empty but the size is honest, so a lost body is distinguishable from a genuinely empty one; see docs/design/WS_RECORDER_DROP_RETHINK.md L1.5)"
      constraints one_of: [:inline_text, :inline_binary, :file, :capture_failed]
    end

    attribute :response_is_truncated, :boolean do
      description "Whether the response body was truncated due to size limits"
      default false
    end

    attribute :response_body_decompressed, :boolean do
      description "Whether the response body was decompressed before storage"
      default false
    end

    attribute :response_time_us, :integer do
      description "Total time from request arrival to response send start in microseconds"
    end

    attribute :first_byte_response_time_us, :integer do
      allow_nil? true

      description "Time from request arrival to the first byte of the response head in microseconds"
    end

    attribute :request_body_received_us, :integer do
      allow_nil? true

      description "Time from request arrival to the last request-body byte in microseconds (nil for bodyless requests)"
    end

    # Feature 038: who ended the exchange, where and why. NULL means the
    # exchange completed — there is no value for the normal case, the way
    # HAProxy spells a normal session `--`. Also NULL on every row recorded
    # before the feature, which is the same statement.
    attribute :termination, :atom do
      allow_nil? true

      constraints one_of: [
                    :client_aborted,
                    :upstream_aborted,
                    :proxy_refused,
                    :proxy_error
                  ]

      description "Who ended the exchange early: :client_aborted, :upstream_aborted, :proxy_refused (the proxy deliberately said no) or :proxy_error (the proxy failed). NULL = the exchange completed"
    end

    attribute :termination_phase, :atom do
      allow_nil? true
      constraints one_of: [:request_body, :awaiting_response_head, :response_body]

      description "Phase at which a terminated exchange ended; NULL when it completed"
    end

    attribute :termination_reason, :atom do
      allow_nil? true

      constraints one_of: Termination.reasons()

      description "Bounded termination reason (vocabulary owned by Alternera.Proxy.Streaming.Termination); NULL when the exchange completed"
    end

    attribute :response_delivered_bytes, :integer do
      allow_nil? true

      description "Response body bytes that actually reached the client (feature 038). NULL on pre-feature rows"
    end

    attribute :response_advertised_bytes, :integer do
      allow_nil? true

      description "Response Content-Length as declared by the response head; NULL when chunked/length-less/no head"
    end

    attribute :retry_count, :integer do
      description "Number of retries attempted before getting the response"
      default 0
    end

    attribute :responded_at, :utc_datetime_usec do
      allow_nil? true
      description "Timestamp when the response was received"
    end

    # Pipelines tracking
    attribute :applied_pipeline_ids, {:array, :uuid} do
      default []
      description "IDs of pipelines that were applied to this exchange"
    end

    # The saved state each of them ran at (`Pipeline.revision`), so the
    # exchange's pipelines are shown as they ran (`Pipelines.Revisions`)
    # whether or not their executions were recorded. Includes the pipelines
    # their Call steps ran. `{}` on rows recorded before revisions.
    attribute :applied_pipeline_revisions, :map do
      allow_nil? false
      default %{}

      description "The revision each pipeline that ran on this exchange was at, by pipeline id (a pipeline a Call step ran among them); empty on exchanges recorded before revisions existed, or when no pipeline applied"
    end

    attribute :compiled_pipelines_version, :integer do
      allow_nil? true
      description "Version of compiled pipelines used for evaluation (if compiled mode was used)"
    end

    attribute :pipeline_evaluation_time_us, :integer do
      allow_nil? true
      description "Time taken to evaluate pipelines in microseconds"
    end

    attribute :pipeline_evaluation_mode, :atom do
      allow_nil? true
      # `:no_host_rules` is what exchanges recorded before pipelines replaced
      # routing rules wrote; it stays readable until retention has removed
      # those rows. New exchanges write `:no_host_pipelines`.
      constraints one_of: [
                    :compiled,
                    :interpreted,
                    :interpreted_cached,
                    :no_host_pipelines,
                    :no_host_rules,
                    :api_access
                  ]

      description "Whether pipelines were evaluated in compiled or interpreted mode (with optional caching), or skipped because no pipeline's host pattern matched, or because an API that checks access refused the request (api_access)"
    end

    attribute :test_matching_time_us, :integer do
      allow_nil? true

      description "The request's test decision window in microseconds: from the first test lookup to its answer, both passes summed when the body was matched; nil when matching never ran"
    end

    attribute :test_matching_mode, :atom do
      allow_nil? true
      constraints one_of: [:compiled, :interpreted, :no_host_tests, :skipped]

      description "How the test decision was answered: compiled or interpreted evaluation, no test for the host (answered before any evaluation), or skipped (matching never ran)"
    end

    # Mock/Test tracking
    attribute :executed_test_id, :uuid do
      allow_nil? true
      description "ID of the test/mock that was executed for this exchange"
    end

    attribute :test_execution_id, :uuid do
      allow_nil? true
      description "ID of the test execution record for this exchange"
    end

    attribute :test_assertion_failed, :boolean do
      default false
      description "Whether mock request assertions failed for this exchange"
    end

    # Connection tracking
    attribute :inbound_connection_id, :uuid do
      allow_nil? true
      description "The inbound client connection this exchange arrived on"
    end

    attribute :outbound_connection_id, :uuid do
      allow_nil? true
      description "The outbound upstream connection this exchange was sent over"
    end

    # Traffic direction (feature 026: reverse-proxy support)
    attribute :direction, :atom do
      allow_nil? false
      default :forward
      constraints one_of: [:forward, :reverse]

      description "Traffic direction: :forward (outbound/explicit proxy) or :reverse " <>
                    "(inbound reverse-proxy site ingress)"
    end

    attribute :reverse_site_id, :uuid do
      allow_nil? true

      description "The Alternera.Proxy.ReverseSite this exchange was recorded " <>
                    "through (nil for :forward exchanges). No DB foreign key: " <>
                    "http_exchanges is PARTITION BY LIST (tenant_id) and Postgres " <>
                    "does not support FKs to partitioned tables in this codebase " <>
                    "(see test_execution_id/executed_test_id above for the same " <>
                    "pattern). This is a soft reference: a deleted site's id is " <>
                    "NOT nilified on these append-only audit rows — historical " <>
                    "exchanges retain the now-deleted site id (it simply no longer " <>
                    "resolves), which is acceptable for an audit table."
    end

    attribute :environment_id, :uuid do
      allow_nil? true
      public? true

      description "The Testing.Environment the request ran in " <>
                    "(`Proxy.RequestEnvironment`: the client's, else the " <>
                    "reverse site's), nil for none. A soft reference like " <>
                    "reverse_site_id: a deleted environment's id stays on the row."
    end

    # Trailing headers (trailers sent after the body)
    attribute :request_trailing_headers, :map do
      description "HTTP request trailing headers (sent after the body) as key-value pairs"
      default %{}
    end

    attribute :response_trailing_headers, :map do
      description "HTTP response trailing headers (sent after the body) as key-value pairs"
      default %{}
    end

    create_timestamp :created_at, public?: true
    # No update_timestamp since this resource is immutable
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      description "The tenant this exchange belongs to"
      # Public so the nested JSON:API `get` route
      # `/tenants/:tenant_id/http-exchanges/:id` can scope the lookup on the
      # `:tenant_id` path param — AshJsonApi builds that filter from the public
      # field set, and a private `tenant_id` makes it raise
      # `Ash.Error.Query.NoSuchField`, which surfaces as a bare 400. Not in
      # `default_fields`, so it stays out of responses. Same reason as
      # `TenantCertificate.tenant_id`; index routes never needed it.
      public? true
    end

    belongs_to :client, Alternera.Accounts.Client do
      allow_nil? true
      description "The client who made the request"
    end

    belongs_to :test_execution, Alternera.Testing.TestExecution do
      allow_nil? true
      description "The test execution record for this exchange"
      define_attribute? false
      attribute_type :uuid
    end

    # Reverse side of `test_executions.http_exchange_id`. Mocks stamp
    # `test_execution_id` on the exchange row up front, but spy executions are
    # created AFTER the exchange is inserted and only point back via
    # `http_exchange_id` — so anything that must see both kinds of execution
    # (advanced search's Test Result filter) has to go through this side.
    has_many :test_executions, Alternera.Testing.TestExecution do
      destination_attribute :http_exchange_id
      description "All test executions (mock or spy) recorded against this exchange"
    end
  end

  # The two halves of the pipelines' time, so a search can sort and filter
  # on them like a column (`Search.Fields.HttpExchange`). Computed in SQL
  # from the `pipeline_time` fact of `metadata` (`ExchangeMetadata`), so
  # an Ash sort and filter work on them unchanged; load them to read them
  # off a row, as the search's in-memory sort does.
  calculations do
    # Three values that used to be columns of their own, each a pure
    # function of another column (verified equal on every recorded row), so
    # they are computed instead of stored twice. Public and named as the
    # columns were: the search fields, saved searches, filters and the
    # JSON:API output keep reading them by name.
    calculate :pipelines_applied,
              :boolean,
              expr(fragment("cardinality(?) > 0", applied_pipeline_ids)) do
      public? true

      description "Whether any pipeline was applied to this exchange (derived from applied_pipeline_ids)"
    end

    calculate :test_executed, :boolean, expr(not is_nil(executed_test_id)) do
      public? true

      description "Whether this exchange was served by a mock/test (derived from executed_test_id)"
    end

    # NULL trace_id means the exchange's own id is its trace.
    calculate :effective_trace_id,
              :string,
              expr(fragment("replace(CAST(COALESCE(?, ?) AS text), '-', '')", trace_id, id)) do
      public? true

      description "The exchange's trace as 32 lowercase hex (W3C trace-id): its trace_id, else its own id."
    end

    # `request_headers` keys are stored in the case the client sent them, so
    # the lookup is case-insensitive. A map holding the header under two
    # spellings answers the one whose key sorts first byte by byte, as
    # `user_agent/1` does in Elixir, so the two never disagree.
    calculate :user_agent,
              :string,
              expr(
                fragment(
                  "(SELECT kv.value FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv WHERE lower(kv.key) = 'user-agent' ORDER BY kv.key COLLATE \"C\" LIMIT 1)",
                  request_headers
                )
              ) do
      public? true
      description "User-Agent request header value (derived from request_headers)"
    end

    # What the table's Pipelines badge shows and its header sorts by: match,
    # request and response (`s`), less the part of them the steps spent
    # waiting on calls outside the proxy (`o`, `outbound`; absent on rows
    # recorded before it, and taken as 0 then or when not positive), capped
    # at the sum. `HttpExchangeComponents.pipeline_time_total/1` is the same
    # rule in Elixir, for live rows that never pass through this; the two
    # are pinned together by `query_builder_pipeline_time_test.exs`. `LEAST`
    # rather than `GREATEST(s - o, 0)`: both skip NULL arguments, but `s - …`
    # stays NULL on a row recorded with pipelines before `pipeline_time`,
    # so the `COALESCE` falls back to the engine's window, the time its
    # badge shows; 0 when no pipeline applied.
    calculate :pipeline_time_us,
              :integer,
              expr(
                fragment(
                  "CASE WHEN cardinality(?) > 0 THEN COALESCE((SELECT t.s - LEAST(GREATEST(COALESCE(t.o, 0), 0), t.s) FROM (SELECT (p.pt->>'match')::bigint + (p.pt->>'request')::bigint + (p.pt->>'response')::bigint AS s, (p.pt->>'outbound')::bigint AS o FROM (SELECT ?->'pipeline_time' AS pt) AS p) AS t), ?) ELSE 0 END",
                  applied_pipeline_ids,
                  metadata,
                  pipeline_evaluation_time_us
                )
              ) do
      public? true

      description "Microseconds the pipelines took on the exchange: matching and the request " <>
                    "and response phases, without the time their steps waited on calls " <>
                    "outside the proxy; 0 when no pipeline applied."
    end

    # The engine's window less its steps. A row without `pipeline_time`
    # (no pipeline applied, or recorded before the fact existed) has the
    # engine's window alone, which is all match when no step ran in it.
    calculate :pipeline_match_us,
              :integer,
              expr(
                fragment(
                  "COALESCE((?->'pipeline_time'->>'match')::bigint, ?)",
                  metadata,
                  pipeline_evaluation_time_us
                )
              ) do
      public? true

      description "Microseconds the pipelines spent matching the exchange: host check, " <>
                    "lookup, matching and the cascade's bookkeeping."
    end

    # The request and response phases together. 0 when no pipeline
    # applied; nil for a row with pipelines recorded before
    # `pipeline_time` existed, whose split is unknown.
    calculate :pipeline_execution_us,
              :integer,
              expr(
                fragment(
                  "CASE WHEN cardinality(?) > 0 THEN (?->'pipeline_time'->>'request')::bigint + (?->'pipeline_time'->>'response')::bigint ELSE 0 END",
                  applied_pipeline_ids,
                  metadata,
                  metadata
                )
              ) do
      public? true

      description "Microseconds the applied pipelines' request and response phases cost the " <>
                    "exchange, steps and held bodies included; 0 when no pipeline applied."
    end

    # Each phase of `pipeline_execution_us` on its own, for the Search
    # table's columns: 0 when no pipeline applied, nil for a row with
    # pipelines recorded before `pipeline_time` existed.
    calculate :pipeline_request_us,
              :integer,
              expr(
                fragment(
                  "CASE WHEN cardinality(?) > 0 THEN (?->'pipeline_time'->>'request')::bigint ELSE 0 END",
                  applied_pipeline_ids,
                  metadata
                )
              ) do
      public? true

      description "Microseconds the applied pipelines' request phase cost the exchange, steps " <>
                    "and a held request body included; 0 when no pipeline applied."
    end

    calculate :pipeline_response_us,
              :integer,
              expr(
                fragment(
                  "CASE WHEN cardinality(?) > 0 THEN (?->'pipeline_time'->>'response')::bigint ELSE 0 END",
                  applied_pipeline_ids,
                  metadata
                )
              ) do
      public? true

      description "Microseconds the applied pipelines' response phase cost the exchange, steps " <>
                    "and a held response body included; 0 when no pipeline applied."
    end

    # The `reductions` piece of `pipeline_time`, for the Search table's
    # column: 0 when no pipeline applied, nil for a row with pipelines
    # recorded before the piece existed.
    calculate :pipeline_reductions,
              :integer,
              expr(
                fragment(
                  "CASE WHEN cardinality(?) > 0 THEN (?->'pipeline_time'->>'reductions')::bigint ELSE 0 END",
                  applied_pipeline_ids,
                  metadata
                )
              ) do
      public? true

      description "Reductions the applied pipelines' steps spent on the exchange, every " <>
                    "phase's and called pipelines' included; 0 when no pipeline applied."
    end

    # The `test_kind` fact of `metadata` (`ExchangeMetadata`), so the
    # Search table can show and sort it as a column.
    calculate :test_kind,
              :string,
              expr(fragment("?->>'test_kind'", metadata)) do
      public? true

      description ~s{"mock" when a mock answered the exchange, "spy" when a spy watched it; } <>
                    "nil when no test ran."
    end

    # The `draft` fact of `metadata` (`Proxy.DraftCall.recorded/1`) in one
    # word, for the Search column and its filter.
    calculate :draft_ran,
              :string,
              expr(
                fragment(
                  "CASE WHEN ?->'draft'->>'refused' IS NOT NULL THEN 'refused' ELSE coalesce(?->'draft'->>'reference', ?->'draft'->>'ran') END",
                  metadata,
                  metadata,
                  metadata
                )
              ) do
      public? true

      description ~s{The reference of the request whose drafts the exchange ran (the last eight } <>
                    ~s{characters of the request's id), "saved" when it ran the pipelines as saved, } <>
                    ~s{"refused" when its Alternera-Draft header was not accepted; nil otherwise.}
    end

    # The part of the request and response phases the steps spent waiting
    # on calls outside the proxy (the `pipeline_time` fact's
    # `outbound`). 0 when no pipeline applied; nil for a row with pipelines
    # recorded before `outbound` existed.
    calculate :pipeline_outbound_us,
              :integer,
              expr(
                fragment(
                  "CASE WHEN cardinality(?) > 0 THEN (?->'pipeline_time'->>'outbound')::bigint ELSE 0 END",
                  applied_pipeline_ids,
                  metadata
                )
              ) do
      public? true

      description "Microseconds the applied pipelines' steps spent waiting on calls outside " <>
                    "the proxy (Request steps); 0 when no pipeline applied."
    end
  end

  @doc """
  The `user_agent` calculation, in Elixir, for a caller that holds the
  request headers already (masked ones, for an output that masks): the
  value of the `user-agent` entry, whatever its case, or nil. A map holding
  the header under two spellings answers the one whose key sorts first byte
  by byte, as the calculation's `ORDER BY kv.key COLLATE "C"` does.
  """
  @spec user_agent(map() | nil) :: String.t() | nil
  def user_agent(headers) when is_map(headers) do
    headers
    |> Enum.filter(fn {key, _value} -> String.downcase(to_string(key)) == "user-agent" end)
    |> Enum.min_by(fn {key, _value} -> to_string(key) end, fn -> nil end)
    |> case do
      {_key, value} -> to_string(value)
      nil -> nil
    end
  end

  def user_agent(_headers), do: nil
end
