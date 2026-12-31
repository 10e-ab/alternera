defmodule Alternera.Mcp.ProxyTools do
  @moduledoc """
  MCP tools for accessing HTTP log data with filtering capabilities.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.BodyEgress
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.QueryGuards
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Partition.FileCleanup
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TraceContext
  alias Alternera.Search.QueryBuilder
  alias Alternera.Search.Timeline
  require Ash.Query
  require Logger

  json_api do
    type "traffic-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/http-exchanges/search", :search_http_proxy_logs
      route :get, "/http-exchanges/timeline", :get_http_traffic_timeline
      route :get, "/http-exchanges/:exchange_id/body", :get_http_exchange_body
    end
  end

  actions do
    action :search_http_proxy_logs, :map do
      description """
      Search recorded HTTP exchanges, newest first. Give request_id, or a time range:
      hours, or date_from/date_to. Times are UTC. Text filters take | for OR.

      Answers at most `limit` rows; `more: true` says that others match too. A row is
      short: id, timestamp, method, url, status_code, response_time_us, termination, and
      when they apply `correlation_id`, `forwarded_url` (where a pipeline sent it instead),
      `parent_exchange_id` (the exchange whose pipeline made this call), `simulated` with
      `simulation_run_id`, and `dropped_request_headers`: the names of forwarding headers a
      reverse site dropped before sign-in and the pipelines. `detail: true`, or a
      request_id, adds headers, query parameters, the client, the trace and the start of
      each body.
      """

      argument :methods, {:array, :string} do
        description "Filter by HTTP methods (e.g., ['GET', 'POST'])"
        default []
      end

      argument :status, :string do
        description "Filter by status code or range (e.g., '200', '2xx', '4xx')"
      end

      argument :url_contains, :string do
        description "Filter by URL content, ignoring the query string; use query_params_contain for that (supports | for OR: 'orders|payments')"
      end

      argument :query_params_contain, :string do
        description "Filter by query parameters (supports | for OR)"
      end

      argument :headers_contain, :string do
        description "Filter by headers content, dropped ones too (supports | for OR)"
      end

      argument :body_contains, :string do
        description "Filter by body content (supports | for OR)"
      end

      argument :all, :string do
        description "Case-insensitive substring match over method, URL (and the URL a pipeline forwarded the request to), request and response headers, and request and response text bodies (supports | for OR)"
      end

      argument :request_id, :string do
        description "Filter by specific request ID"
      end

      argument :date_from, :string do
        description "ISO 8601, UTC without an offset: convert a time the user gave from their zone"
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

      argument :client_protocol, :string do
        description "Filter by client protocol (e.g., 'HTTP/1.1', 'HTTP/2')"
      end

      argument :parent_exchange_id, :string do
        description "Only the calls made by this exchange's pipeline through Request steps (the exchange UUID)"
      end

      argument :trace_id, :string do
        description "Only the exchanges of this trace: 32 hex digits, a UUID or a whole traceparent " <>
                      "(the client's exchange and every call its pipelines made, at any depth)"
      end

      argument :simulation, :string do
        description "only: what simulations sent and the calls it led to; without: all but that; or one run's id"
      end

      argument :correlation_id, :string do
        description "Exact value of the tenant's correlation_header"
      end

      argument :termination, :string do
        description "Filter by how the exchange ended: 'completed' (includes rows recorded " <>
                      "before terminations existed), 'client_aborted', 'upstream_aborted', " <>
                      "'proxy_refused', 'proxy_error', or 'terminated' (any of the four)"
      end

      argument :hours, :integer do
        description "Convenience: filter to last N hours (alternative to date_from/date_to)"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 20
        constraints max: 1000, min: 1
      end

      argument :detail, :boolean do
        description "Headers, query parameters and body starts too, about 2 KB a row"
        default false
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:request_id]),
             :ok <- known_simulation(input.arguments[:simulation]) do
          try do
            # Get the actor and tenant from the context
            actor = Map.get(context, :actor)
            tenant_id = context.tenant

            scope = MaskingAccess.scope(actor, tenant_id)

            # Build the query with filters and scan cap
            query = build_filtered_query(input.arguments, tenant_id, scope)

            # Execute the query with tenant context
            read_opts =
              if tenant_id do
                [actor: actor, tenant: tenant_id]
              else
                [actor: Alternera.SystemActor.new()]
              end

            case Ash.read(query, read_opts) do
              {:ok, logs} ->
                # Transform to response format, masked unless the caller
                # may see the recorded values
                {logs, rest} = Enum.split(logs, search_limit(input.arguments))
                results = search_rows(logs, input.arguments, scope)

                {:ok,
                 if(rest == [],
                   do: %{logs: results, count: length(results)},
                   else: %{logs: results, count: length(results), more: true}
                 )}

              {:error, error} ->
                Logger.error("Failed to fetch HTTP logs: #{inspect(error)}")
                {:error, "Failed to fetch HTTP logs: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_http_proxy_logs: #{Exception.message(error)}")
              ToolFailure.rescued(error)
          end
        end
      end
    end

    action :get_http_traffic_timeline, :map do
      description """
      Count the HTTP exchanges that match a search, in total and per time bucket: the Search
      page's timeline. The filters are those of search_http_proxy_logs (no limit, no request_id)
      and counts every match in the range, so it answers "how many" where a search stops at
      its limit.

      REQUIRED: a date range (date_from/date_to) or hours. At most 500 buckets.
      A text filter (body_contains, headers_contain, all) reads every exchange in the
      range, so keep the range short with one.

      Returns `total`, the range counted (`from`, `to`), the bucket size (`resolution`,
      `bucket_seconds`; chosen from the range as the page does unless `resolution` is
      given) and `buckets`, oldest first, each `start` and `count`; empty buckets are left
      out.
      """

      argument :methods, {:array, :string} do
        description "GET, POST"
        default []
      end

      argument :status, :string do
        description "200 or 4xx"
      end

      argument :url_contains, :string do
        description "URL contains, query string excluded"
      end

      argument :query_params_contain, :string do
        description "Query string contains"
      end

      argument :headers_contain, :string do
        description "Headers contain"
      end

      argument :body_contains, :string do
        description "Body contains"
      end

      argument :all, :string do
        description "Any of them contains"
      end

      argument :date_from, :string do
        description "ISO 8601, UTC without an offset: convert a time the user gave from their zone"
      end

      argument :date_to, :string do
        description "As date_from"
      end

      argument :response_time_min, :integer do
        description "Milliseconds"
      end

      argument :response_time_max, :integer do
        description "Milliseconds"
      end

      argument :request_body_size, :string do
        description ">100KB or <1MB"
      end

      argument :response_body_size, :string do
        description ">100KB or <1MB"
      end

      argument :client_protocol, :string do
        description "HTTP/1.1 or HTTP/2"
      end

      argument :parent_exchange_id, :string do
        description "Only the calls this exchange's pipeline made"
      end

      argument :trace_id, :string do
        description "Only the exchanges of this trace"
      end

      argument :simulation, :string do
        description "only, without, or a run's id"
      end

      argument :correlation_id, :string do
        description "Exact value of the tenant's correlation_header"
      end

      argument :termination, :string do
        description "'completed', 'client_aborted', 'upstream_aborted', 'proxy_refused', 'proxy_error' or 'terminated' (any but completed)"
      end

      argument :hours, :integer do
        description "The last N hours"
      end

      argument :resolution, :string do
        description "Bucket size: one_second, seconds (10 s), minutes, ten_minutes, hours, " <>
                      "four_hours or days; default from the range, as the Search page picks it"
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, []),
             :ok <- known_simulation(input.arguments[:simulation]),
             {:ok, resolution} <- timeline_resolution(input.arguments[:resolution]) do
          traffic_timeline(input.arguments, resolution, context)
        end
      end
    end

    action :get_http_exchange_body, :map do
      description """
      Download the full body content for a specific HTTP exchange.

      Returns the complete request or response body for a given exchange ID.
      For bodies larger than ~1MB, content will be truncated to fit MCP protocol limits.

      If save_to_file is provided, the body will be saved to that file path instead of
      being returned, bypassing MCP size limits.
      """

      argument :exchange_id, :string do
        description "UUID of the HTTP exchange"
        allow_nil? false
      end

      argument :body_type, :string do
        description "Either 'request' or 'response'"
        allow_nil? false
      end

      argument :save_to_file, :string do
        description "Optional relative path in the tenant's export folder to save the body to instead of " <>
                      "returning it: no absolute path, `..` or overwrite, within a quota. developer or above."

        allow_nil? true
      end

      run fn input, context ->
        require Logger
        alias Alternera.BodyStorage

        try do
          # Get the actor and tenant from the context
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          exchange_id = input.arguments[:exchange_id]
          body_type = input.arguments[:body_type]
          save_to_file = input.arguments[:save_to_file]

          # Validate body_type
          unless body_type in ["request", "response"] do
            throw({:error, "body_type must be 'request' or 'response'"})
          end

          # Fetch the exchange
          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.get(HttpExchange, exchange_id, read_opts) do
            {:ok, nil} ->
              {:error, "Exchange not found"}

            {:ok, exchange} ->
              # Get the body based on type
              body_type_atom = String.to_existing_atom(body_type)
              scope = MaskingAccess.scope(actor, tenant_id)

              if save_to_file do
                # Save to file mode
                with {:ok, export_tenant_id} <- export_tenant(actor, tenant_id) do
                  save_body_to_file(
                    exchange,
                    body_type_atom,
                    save_to_file,
                    scope,
                    export_tenant_id
                  )
                end
              else
                # Return via MCP mode
                retrieve_and_format_body(exchange, body_type_atom, scope)
              end

            {:error, error} ->
              Logger.error("Failed to fetch exchange #{exchange_id}: #{inspect(error)}")
              {:error, "Failed to fetch exchange: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_http_exchange_body: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end
  end

  # MCP protocol limit - keep under 1MB
  @max_text_size 1_000_000
  # Account for Base64 encoding overhead (~33% increase)
  @max_binary_size 750_000

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # The timeline counts every match in the range, as the Search page's chart
  # does: no scan cap (each bucket is its own bounded COUNT) and no limit.
  # One COUNT per bucket, run in the MCP request, so the number of buckets is
  # capped: a fine resolution over a long range is refused, not walked.
  @timeline_resolutions ~w(one_second seconds minutes ten_minutes hours four_hours days)
  @max_timeline_buckets 500
  # And the walk as a whole has a deadline: a text filter scans every exchange
  # in each bucket, so 500 cheap buckets can still add up. Past it the tool
  # refuses rather than return a count that is short.
  @timeline_budget_ms 60_000

  defp timeline_resolution(nil), do: {:ok, nil}

  defp timeline_resolution(value) when value in @timeline_resolutions,
    do: {:ok, String.to_existing_atom(value)}

  defp timeline_resolution(value),
    do:
      {:error,
       "resolution must be one of #{Enum.join(@timeline_resolutions, ", ")}, not #{inspect(value)}"}

  defp traffic_timeline(arguments, resolution, context) do
    actor = Map.get(context, :actor)
    tenant_id = context.tenant
    scope = MaskingAccess.scope(actor, tenant_id)
    {query, from, to} = build_filtered_query(arguments, tenant_id, scope, :timeline)
    resolution = resolution || Timeline.calculate_resolution(from, to)

    with :ok <- check_bucket_count(from, to, resolution),
         {:ok, %{query: base_query}} <- timeline_base_query(query, actor, tenant_id),
         request = %{
           tenant_id: tenant_id,
           from: from,
           to: to,
           resolution: resolution,
           base_query: base_query
         },
         {:ok, buckets} <- timeline_buckets(request, nil, [], deadline()) do
      {:ok,
       %{
         total: buckets |> Enum.map(& &1.count) |> Enum.sum(),
         from: from,
         to: to,
         resolution: to_string(request.resolution),
         bucket_seconds: Timeline.bucket_duration_seconds(request.resolution),
         buckets:
           buckets
           |> Enum.filter(&(&1.count > 0))
           |> Enum.map(&%{start: &1.bucket_start, count: &1.count})
       }}
    else
      {:refused, message} ->
        {:error, message}

      {:error, error} ->
        Logger.error("Failed to count HTTP traffic for the timeline: #{inspect(error)}")
        {:error, "Failed to count HTTP traffic: #{inspect(error)}"}
    end
  end

  defp timeline_base_query(query, actor, tenant_id) do
    query
    |> Ash.Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Ash.data_layer_query()
  end

  defp check_bucket_count(from, to, resolution) do
    # Buckets are aligned to multiples of their size (`Timeline`), so count
    # the aligned buckets the range touches, not the range divided by one.
    bucket_seconds = Timeline.bucket_duration_seconds(resolution)

    buckets =
      div(DateTime.to_unix(to), bucket_seconds) - div(DateTime.to_unix(from), bucket_seconds) + 1

    if buckets <= @max_timeline_buckets do
      :ok
    else
      {:refused,
       "#{buckets} #{resolution} buckets is more than the #{@max_timeline_buckets} " <>
         "this tool counts: pick a coarser resolution or a shorter range"}
    end
  end

  # `Timeline` walks from the newest bucket back; prepending each older one
  # leaves the list oldest first.
  # `:mcp_timeline_budget_ms` overrides the budget, for the test of the refusal.
  defp timeline_budget_ms,
    do: Application.get_env(:alternera, :mcp_timeline_budget_ms, @timeline_budget_ms)

  defp deadline, do: System.monotonic_time(:millisecond) + timeline_budget_ms()

  defp timeline_buckets(request, continuation, acc, deadline) do
    if System.monotonic_time(:millisecond) > deadline do
      Logger.warning(
        "[ProxyTools] get_http_traffic_timeline stopped after #{timeline_budget_ms()} ms " <>
          "(#{length(acc)} bucket(s) counted)"
      )

      {:refused,
       "Counting took longer than #{timeline_budget_ms()} ms: " <>
         "shorten the range or drop a text filter"}
    else
      timeline_bucket(request, continuation, acc, deadline)
    end
  end

  defp timeline_bucket(request, continuation, acc, deadline) do
    case Timeline.load_timeline_batch(request, continuation) do
      {:ok, buckets, nil} -> {:ok, buckets ++ acc}
      {:ok, buckets, next} -> timeline_buckets(request, next, buckets ++ acc, deadline)
      {:error, _} = error -> error
    end
  end

  defp build_filtered_query(arguments, tenant_id, scope) do
    {query, _from, _to} = build_filtered_query(arguments, tenant_id, scope, :search)
    query
  end

  # Builds the Ash query with all filters applied (QueryBuilder).
  # `:search` lists at most `limit` rows, newest first, within the scan cap;
  # `:timeline` keeps every match in the range and returns the range with it.
  defp build_filtered_query(arguments, tenant_id, scope, purpose) do
    import Ash.Query
    # Ensure limit is extracted properly
    # One more than is answered, to say that there is more.
    limit = search_limit(arguments) + 1

    # Parse date strings to DateTime, with hours fallback
    {from_date, to_date} =
      QueryGuards.resolve_date_range(arguments, &parse_date_arg/1,
        tenant_id: tenant_id,
        # Named `request_id`, but it filters on the primary key.
        primary_key: :request_id
      )

    # Apply scan cap when column filters are active
    filter_count =
      [
        :methods,
        :status,
        :url_contains,
        :query_params_contain,
        :headers_contain,
        :body_contains,
        :response_time_min,
        :response_time_max,
        :request_body_size,
        :response_body_size,
        :client_protocol,
        :parent_exchange_id,
        :trace_id,
        :simulation,
        :correlation_id,
        :termination,
        :all
      ]
      |> Enum.count(fn field ->
        val = arguments[field]
        val != nil and val != "" and val != []
      end)

    # A search may leave `to_date` open (no upper bound on the query); the
    # timeline cannot: its buckets are laid out back from `to`, so an open end
    # means now.
    {from_date, to_date} =
      if purpose == :search,
        do:
          QueryGuards.apply_scan_cap(
            from_date,
            to_date,
            tenant_id,
            "http_exchanges",
            filter_count
          ),
        else: {from_date, to_date || DateTime.utc_now()}

    base =
      HttpExchange
      |> QueryBuilder.gate_masked_search(scope)
      |> apply_request_id_filter(arguments[:request_id])
      |> QueryBuilder.apply_date_range_filter(from_date, to_date)

    base =
      if purpose == :search,
        do: base |> sort(id: :desc) |> limit(limit),
        else: base

    query =
      base
      |> QueryBuilder.apply_method_filter(arguments[:methods])
      |> QueryBuilder.apply_url_filter(arguments[:url_contains])
      |> QueryBuilder.apply_query_params_filter(arguments[:query_params_contain])
      |> QueryBuilder.apply_headers_filter(arguments[:headers_contain])
      |> QueryBuilder.apply_body_filter(arguments[:body_contains])
      |> QueryBuilder.apply_response_time_filter(
        arguments[:response_time_min],
        arguments[:response_time_max]
      )
      |> QueryBuilder.apply_body_size_filter(:request_body_size, arguments[:request_body_size])
      |> QueryBuilder.apply_body_size_filter(:response_body_size, arguments[:response_body_size])
      |> QueryBuilder.apply_status_filter(arguments[:status])
      |> QueryBuilder.apply_client_protocol_filter(arguments[:client_protocol])
      |> QueryBuilder.apply_parent_exchange_filter(arguments[:parent_exchange_id])
      |> QueryBuilder.apply_trace_filter(arguments[:trace_id])
      |> QueryBuilder.apply_simulation_filter(arguments[:simulation])
      |> QueryBuilder.apply_correlation_filter(arguments[:correlation_id])
      |> QueryBuilder.apply_termination_filter(arguments[:termination])
      |> QueryBuilder.apply_all_filter(arguments[:all])

    {query, from_date, to_date}
  end

  # The query leaves out a filter it cannot read, and the answer would then be
  # taken for a filtered one.
  defp known_simulation(value) do
    case QueryBuilder.parse_simulation_filter(value) do
      :error ->
        Logger.warning("[ProxyTools] refused the simulation filter #{inspect(value)}")

        {:error,
         "simulation #{inspect(value)} is not known: give only, without, or the id of a run"}

      _known ->
        :ok
    end
  end

  defp search_limit(arguments),
    do: Map.get(arguments, :limit) || Map.get(arguments, "limit") || 20

  # One exchange asked for by its id is wanted whole.
  defp search_rows(logs, arguments, scope) do
    if arguments[:detail] == true or arguments[:request_id] not in [nil, ""],
      do: format_results(logs, scope),
      else: Enum.map(logs, &short_row(&1, scope))
  end

  defp short_row(exchange, scope) do
    %{
      id: exchange.id,
      timestamp: exchange.requested_at,
      method: exchange.method,
      url: DataMasker.mask_url_query(exchange.url, scope),
      status_code: exchange.status_code,
      response_time_us: exchange.response_time_us
    }
    |> put_present(:termination, exchange.termination && to_string(exchange.termination))
    |> put_present(:parent_exchange_id, exchange.parent_exchange_id)
    |> put_present(:dropped_request_headers, dropped_names(exchange))
    |> put_correlation_id(
      exchange,
      DataMasker.mask_headers(exchange.request_headers, scope)
    )
    |> put_forwarded_target(exchange, scope)
    |> put_simulation(exchange)
  end

  defp put_present(row, _key, nil), do: row
  defp put_present(row, key, value), do: Map.put(row, key, value)

  defp dropped_names(%{dropped_request_headers: %{} = dropped}) when map_size(dropped) > 0,
    do: Map.keys(dropped)

  defp dropped_names(_exchange), do: nil

  # A request a simulation sent, or a call it led to: no client's traffic.
  defp put_simulation(row, %{simulation_run_id: run_id}) when is_binary(run_id),
    do: Map.merge(row, %{simulated: true, simulation_run_id: run_id})

  defp put_simulation(row, _exchange), do: row

  # Apply exact request ID filter (MCP uses exact match, not partial)
  defp apply_request_id_filter(query, nil), do: query
  defp apply_request_id_filter(query, ""), do: query

  defp apply_request_id_filter(query, request_id) do
    import Ash.Query
    filter(query, id == ^request_id)
  end

  # Parse date argument string to DateTime
  defp parse_date_arg(nil), do: nil
  defp parse_date_arg(""), do: nil

  defp parse_date_arg(date_str) do
    case QueryBuilder.parse_datetime(date_str) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  # Format results for MCP response. Public (undocumented) so
  # `SavedSearchTools.run_saved_search` returns exactly this shape.
  @doc false
  def format_results(exchanges, scope) do
    Enum.map(exchanges, fn exchange ->
      # Get masked data
      masked_headers = DataMasker.mask_headers(exchange.request_headers, scope)
      masked_query_params = DataMasker.mask_query_params(exchange.query_params, scope)

      # Build base request data
      result = %{
        id: exchange.id,
        timestamp: exchange.requested_at,
        method: exchange.method,
        # The screen shows no query string; MCP returns it with the values of
        # masked params replaced, as `headers` and `query_params` are.
        url: DataMasker.mask_url_query(exchange.url, scope),
        headers: masked_headers,
        query_params: masked_query_params,
        client_ip: exchange.client_ip,
        client_protocol: exchange.client_protocol,
        # From the masked headers, so the two agree: `user_agent` is derived
        # from `request_headers`, and the raw value would show what a masking
        # rule hid in `headers`.
        user_agent: HttpExchange.user_agent(masked_headers),
        # The trace as 32 hex, the row's own id when it started one
        # (`Proxy.TraceContext`): the value a backend's logs show.
        trace_id: exchange |> TraceContext.effective() |> TraceContext.to_hex()
      }

      # Feature 038: who ended the exchange, where, why, and the delivered /
      # advertised byte pair — omitted when NULL (rows recorded before the
      # feature), atoms rendered as strings.
      result = put_termination_fields(result, exchange)

      # Where a pipeline sent the request, when not where the client asked
      # (`Proxy.ForwardedTarget`); omitted when NULL. The query is masked as
      # `url`'s is.
      result = put_forwarded_target(result, exchange, scope)

      result = put_simulation(result, exchange)

      # The correlation header's value (`Proxy.CorrelationHeader`); omitted
      # when NULL, masked as that header is.
      result = put_correlation_id(result, exchange, masked_headers)

      # The forwarding headers a reverse site dropped from the client's
      # request (`http_exchanges.dropped_request_headers`); omitted when
      # NULL, masked as `headers` are.
      result =
        case Map.get(exchange, :dropped_request_headers) do
          %{} = dropped when map_size(dropped) > 0 ->
            Map.put(result, :dropped_request_headers, DataMasker.mask_headers(dropped, scope))

          _ ->
            result
        end

      # The exchange whose pipeline's Request step made this call; omitted
      # when this row is not such a call.
      result =
        if exchange.parent_exchange_id,
          do: Map.put(result, :parent_exchange_id, exchange.parent_exchange_id),
          else: result

      # Add request body info if present
      result =
        if exchange.request_body_size && exchange.request_body_size > 0 do
          Map.merge(result, %{
            request_body: get_body_summary_for_exchange(exchange, :request, scope),
            request_body_size: exchange.request_body_size,
            request_content_type: exchange.request_content_type,
            request_body_info: get_body_info(exchange, :request)
          })
        else
          result
        end

      # Add response if present (status_code indicates we have a response)
      if exchange.status_code do
        masked_response_headers = DataMasker.mask_headers(exchange.response_headers, scope)

        response_data = %{
          status_code: exchange.status_code,
          response_headers: masked_response_headers,
          response_time_us: exchange.response_time_us,
          retry_count: exchange.retry_count || 0
        }

        # Add response body info if present
        response_data =
          if exchange.response_body_size && exchange.response_body_size > 0 do
            Map.merge(response_data, %{
              response_body: get_body_summary_for_exchange(exchange, :response, scope),
              response_body_size: exchange.response_body_size,
              response_content_type: exchange.response_content_type,
              response_body_info: get_body_info(exchange, :response)
            })
          else
            response_data
          end

        Map.put(result, :response, response_data)
      else
        result
      end
    end)
  end

  defp put_correlation_id(result, exchange, masked_headers) do
    case CorrelationHeader.mask(
           Map.get(exchange, :correlation_id),
           exchange.request_headers,
           masked_headers
         ) do
      nil -> result
      correlation_id -> Map.put(result, :correlation_id, correlation_id)
    end
  end

  defp put_forwarded_target(result, exchange, scope) do
    result
    |> then(fn acc ->
      case Map.get(exchange, :forwarded_url) do
        url when is_binary(url) ->
          Map.put(acc, :forwarded_url, DataMasker.mask_url_query(url, scope))

        _ ->
          acc
      end
    end)
    |> then(fn acc ->
      case Map.get(exchange, :forwarded_host) do
        host when is_binary(host) -> Map.put(acc, :forwarded_host, host)
        _ -> acc
      end
    end)
  end

  @termination_fields [
    :termination,
    :termination_phase,
    :termination_reason,
    :response_delivered_bytes,
    :response_advertised_bytes
  ]

  defp put_termination_fields(result, exchange) do
    Enum.reduce(@termination_fields, result, fn key, acc ->
      case Map.get(exchange, key) do
        nil -> acc
        value when is_atom(value) -> Map.put(acc, key, Atom.to_string(value))
        value -> Map.put(acc, key, value)
      end
    end)
  end

  # Get a summary of body content for exchanges
  defp get_body_summary_for_exchange(exchange, type, scope) do
    {text_body, binary_body, body_size} =
      case type do
        :request ->
          {exchange.request_text_body, exchange.request_binary_body, exchange.request_body_size}

        :response ->
          {exchange.response_text_body, exchange.response_binary_body,
           exchange.response_body_size}
      end

    cond do
      text_body && text_body != "" ->
        # Mask per tenant mask_body_patterns BEFORE slicing (a masked span may
        # straddle the cut), then return the first 500 characters.
        text_body
        |> DataMasker.mask_body(scope)
        |> String.slice(0, 500)

      binary_body ->
        "[Binary content - #{format_file_size(body_size)}]"

      true ->
        nil
    end
  end

  defp format_file_size(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 2)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 2)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      true -> "#{bytes} bytes"
    end
  end

  defp format_file_size(_), do: "0 bytes"

  # Get metadata about body storage and availability
  defp get_body_info(exchange, type) do
    {storage_type, is_truncated, body_size} =
      case type do
        :request ->
          {exchange.request_storage_type, exchange.request_is_truncated,
           exchange.request_body_size}

        :response ->
          {exchange.response_storage_type, exchange.response_is_truncated,
           exchange.response_body_size}
      end

    # full_body_available means the complete original body can be retrieved
    # For file storage: full body is always available on disk (is_truncated just means UI display is truncated)
    # For inline storage: full body is only available if not truncated during storage
    full_body_available =
      case storage_type do
        :file -> true
        _ -> not is_truncated
      end

    %{
      storage_type: storage_type,
      is_truncated: is_truncated,
      full_body_available: full_body_available,
      size: body_size
    }
  end

  # Retrieve and format body content for MCP response
  defp retrieve_and_format_body(exchange, body_type, scope) do
    body_fields = BodyEgress.body_fields(exchange, body_type)

    if body_fields.body_size == 0 || body_fields.body_size == nil do
      {:error, "No #{body_type} body available for this exchange"}
    else
      storage_result = build_storage_result(body_fields)

      with {:ok, body_content} <- retrieve_body_content(storage_result),
           {:ok, body_content, _decompressed?} <-
             BodyEgress.decompress(body_content, body_fields, scope) do
        format_body_for_mcp(
          body_content,
          body_fields.content_type,
          body_fields.body_size,
          body_fields.storage_type,
          body_fields.is_truncated,
          scope
        )
      end
    end
  end

  # Save body content directly to a file, bypassing MCP size limits
  defp save_body_to_file(exchange, body_type, requested_path, scope, tenant_id) do
    require Logger
    alias Alternera.BodyStorage

    body_fields = BodyEgress.body_fields(exchange, body_type)

    if body_fields.body_size == 0 || body_fields.body_size == nil do
      {:error, "No #{body_type} body available for this exchange"}
    else
      storage_result = build_storage_result(body_fields)

      with {:ok, file_path, shown_path} <- resolve_export_path(requested_path, tenant_id),
           {:ok, body_content} <- retrieve_body_content(storage_result),
           {:ok, body_content, decompressed?} <-
             BodyEgress.decompress(body_content, body_fields, scope),
           {body_content, masked?} = BodyEgress.mask_text(body_content, body_fields, scope),
           :ok <- export_has_room(tenant_id, byte_size(body_content)),
           :ok <- write_new_file(file_path, body_content, body_type, body_fields.body_size) do
        {:ok,
         build_save_success_result(shown_path, body_fields, body_content, masked?, decompressed?)}
      end
    end
  end

  # Whose folder of the export directory a save goes to: the request's
  # tenant. A save needs one, a role that writes to the tenant (developer
  # or above: a log viewer only reads, and the files fill a volume every
  # tenant shares), and no conversation key (the assistant, whose
  # reads run without a permission card) gets none: recorded traffic it
  # read could talk it into filling the proxy's disk.
  defp export_tenant(actor, tenant_id) do
    cond do
      not is_binary(tenant_id) ->
        Logger.warning("Refusing MCP body export without a tenant")
        {:error, "save_to_file needs a tenant"}

      not EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :developer]) ->
        Logger.warning(
          "Refusing MCP body export in tenant #{tenant_id}: the role must be developer or above"
        )

        {:error, "save_to_file needs the developer role or above: read the body without it"}

      conversation_key?(actor) ->
        Logger.warning("Refusing MCP body export in tenant #{tenant_id} to a conversation key")

        {:error,
         "save_to_file is not available to the assistant: read the body without it, " <>
           "or ask the user to save it with their own MCP client"}

      true ->
        {:ok, tenant_id}
    end
  end

  defp conversation_key?(actor) do
    match?(
      %{conversation_id: id} when is_binary(id),
      ApiKey.from_actor(actor)
    )
  end

  @export_max_segments 4
  @export_max_segment_bytes 200

  # `save_to_file` comes from the MCP client, so it is untrusted: an absolute
  # path or a `../` escape would let a caller overwrite any file the node can
  # write (API key files, seeds, config). Confine it to the tenant's folder
  # of the export root, so one tenant's key neither reads the names of nor
  # writes over another tenant's exports. The caller is told the path under
  # the export root, not where that root is on the server (the log says).
  defp resolve_export_path(requested_path, tenant_id) do
    root = FileCleanup.mcp_export_dir(tenant_id)

    case Path.safe_relative(requested_path, root) do
      {:ok, relative} when relative not in ["", "."] ->
        if short_enough?(relative) do
          {:ok, Path.join(root, relative), Path.join(tenant_id, relative)}
        else
          {:error,
           "save_to_file may have #{@export_max_segments} parts between slashes at most, " <>
             "each #{@export_max_segment_bytes} bytes at most"}
        end

      _escape_or_empty ->
        Logger.error("Refusing MCP body export outside #{root}: #{inspect(requested_path)}")

        {:error,
         "save_to_file must be a relative path inside the export directory — " <>
           "absolute paths and `..` segments are rejected"}
    end
  end

  # Before anything is created: a name the file system refuses would leave
  # the folders above it, and each folder takes an inode of the volume.
  defp short_enough?(relative) do
    segments = Path.split(relative)

    length(segments) <= @export_max_segments and
      Enum.all?(segments, &(byte_size(&1) <= @export_max_segment_bytes))
  end

  # How much one tenant's folder of the export directory may hold, a folder
  # in it counted as a file. Nothing sweeps the folder while the tenant
  # exists (its deletion removes it): whoever runs the installation removes
  # exports, and until then a full folder refuses further saves instead of filling the
  # volume it shares with body storage.
  @export_max_files 500
  @export_max_bytes 1_073_741_824

  defp export_has_room(tenant_id, new_bytes) do
    limits = Application.get_env(:alternera, :mcp_export_limits, [])
    max_files = Keyword.get(limits, :max_files, @export_max_files)
    max_bytes = Keyword.get(limits, :max_bytes, @export_max_bytes)
    {files, bytes} = export_usage(FileCleanup.mcp_export_dir(tenant_id))

    cond do
      files >= max_files ->
        Logger.warning(
          "Refusing MCP body export: tenant #{tenant_id} holds #{files} exported files"
        )

        {:error,
         "The tenant's export folder is full (#{files} files of #{max_files}): " <>
           "ask whoever runs the installation to remove exported files"}

      bytes + new_bytes > max_bytes ->
        Logger.warning(
          "Refusing MCP body export of #{new_bytes} bytes: tenant #{tenant_id} holds #{bytes} exported bytes"
        )

        {:error,
         "The tenant's export folder has no room for #{new_bytes} bytes " <>
           "(#{bytes} of #{max_bytes} used): ask whoever runs the installation to remove exported files"}

      true ->
        :ok
    end
  end

  # `{files, bytes}` under `dir`, links not followed; a folder is a file too.
  defp export_usage(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce(names, {0, 0}, fn name, {files, bytes} ->
          path = Path.join(dir, name)

          case File.lstat(path) do
            {:ok, %File.Stat{type: :directory}} ->
              {more_files, more_bytes} = export_usage(path)
              {files + 1 + more_files, bytes + more_bytes}

            {:ok, %File.Stat{size: size}} ->
              {files + 1, bytes + size}

            {:error, reason} ->
              Logger.warning("MCP export file #{path} not measured: #{inspect(reason)}")
              {files + 1, bytes}
          end
        end)

      {:error, :enoent} ->
        {0, 0}

      {:error, reason} ->
        Logger.warning("MCP export folder #{dir} not listed: #{inspect(reason)}")
        {0, 0}
    end
  end

  defp build_storage_result(body_fields) do
    %{
      storage_type: body_fields.storage_type,
      content: body_fields.text_body || body_fields.binary_body,
      file_path: body_fields.storage_file_path,
      content_type: body_fields.content_type,
      size: body_fields.body_size,
      is_truncated: body_fields.is_truncated,
      was_decompressed: false
    }
  end

  defp retrieve_body_content(storage_result) do
    require Logger
    alias Alternera.BodyStorage

    case BodyStorage.retrieve_body(storage_result) do
      {:ok, body_content} ->
        {:ok, body_content}

      {:error, :file_not_found} ->
        Logger.error("Body file not found on disk: #{inspect(storage_result[:file_path])}")
        {:error, "Body file not found on disk"}

      {:error, reason} ->
        Logger.error("Failed to retrieve body: #{inspect(reason)}")
        {:error, "Failed to retrieve body content"}
    end
  end

  # Leaves no folder behind when the file is not written.
  defp write_new_file(file_path, body_content, body_type, body_size) do
    missing = missing_folders(Path.dirname(file_path))

    with :ok <- ensure_directory_exists(file_path),
         :ok <- write_body_file(file_path, body_content, body_type, body_size) do
      :ok
    else
      {:error, message} ->
        # The deepest first. One another save has written to is not empty,
        # which `rmdir` refuses.
        Enum.each(missing, &File.rmdir/1)
        {:error, message}
    end
  end

  # The folders to `dir` that are not there yet, the deepest first.
  defp missing_folders(dir) do
    if File.exists?(dir) or Path.dirname(dir) == dir,
      do: [],
      else: [dir | missing_folders(Path.dirname(dir))]
  end

  defp ensure_directory_exists(file_path) do
    require Logger

    case File.mkdir_p(Path.dirname(file_path)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to create directory for #{file_path}: #{inspect(reason)}")
        {:error, "Failed to create directory: #{inspect(reason)}"}
    end
  end

  defp write_body_file(file_path, body_content, body_type, body_size) do
    require Logger

    # Exclusive: a name already taken is refused, never written over.
    case File.write(file_path, body_content, [:exclusive]) do
      :ok ->
        Logger.info("Saved #{body_type} body (#{body_size} bytes) to #{file_path}")
        :ok

      {:error, :eexist} ->
        Logger.warning("Refusing MCP body export over the existing file #{file_path}")
        {:error, "A file of that name exists in the export folder: choose another name"}

      {:error, reason} ->
        Logger.error("Failed to write body to #{file_path}: #{inspect(reason)}")
        {:error, "Failed to write file: #{inspect(reason)}"}
    end
  end

  # `size` is the ORIGINAL stored body size; `written_size` is the byte count
  # actually written, which differs when masking substituted content or the
  # body was decompressed before writing — callers doing byte-exact work need
  # to know the file is not a verbatim copy.
  defp build_save_success_result(file_path, body_fields, written_content, masked?, decompressed?) do
    %{
      saved: true,
      file_path: file_path,
      size: body_fields.body_size,
      written_size: byte_size(written_content),
      masked: masked?,
      decompressed: decompressed?,
      content_type: body_fields.content_type,
      storage_type: body_fields.storage_type,
      was_truncated_at_storage: body_fields.is_truncated
    }
  end

  # Format body content for MCP response, respecting size limits.
  # Every body is masked per the tenant's mask_body_patterns before it leaves
  # the server, as the exchange UI masks what it shows. The content type
  # decides only how the masked bytes are written: as text or as base64.
  defp format_body_for_mcp(
         body_content,
         content_type,
         original_size,
         storage_type,
         was_truncated_at_storage,
         scope
       ) do
    alias Alternera.BodyStorage

    # Determine if content is binary
    is_binary_content = BodyStorage.is_binary_content?(body_content, content_type || "")

    body_content = DataMasker.mask_body(body_content, scope)

    {content, encoding, returned_size, mcp_truncated} =
      if is_binary_content do
        # Binary content - Base64 encode
        encoded = Base.encode64(body_content)
        encoded_size = byte_size(encoded)

        if encoded_size > @max_binary_size do
          # Truncate before encoding to fit MCP limit
          truncated_binary = binary_part(body_content, 0, @max_binary_size)
          truncated_encoded = Base.encode64(truncated_binary)
          {truncated_encoded, "base64", byte_size(truncated_encoded), true}
        else
          {encoded, "base64", encoded_size, false}
        end
      else
        # Text content
        text_size = byte_size(body_content)

        if text_size > @max_text_size do
          # Truncate to fit MCP limit
          truncated = binary_part(body_content, 0, @max_text_size)
          {truncated, "text", byte_size(truncated), true}
        else
          {body_content, "text", text_size, false}
        end
      end

    # Final truncation status - either from storage or from MCP limits
    final_truncated = was_truncated_at_storage || mcp_truncated

    result = %{
      content: content,
      encoding: encoding,
      content_type: content_type || "application/octet-stream",
      original_size: original_size,
      returned_size: returned_size,
      is_truncated: final_truncated,
      truncated_at_storage: was_truncated_at_storage,
      truncated_for_mcp: mcp_truncated,
      storage_type: storage_type
    }

    {:ok, result}
  end
end
