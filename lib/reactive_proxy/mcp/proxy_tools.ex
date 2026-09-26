defmodule ReactiveProxy.Mcp.ProxyTools do
  @moduledoc """
  MCP tools for accessing HTTP log data with filtering capabilities.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Compression
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Mcp.QueryGuards
  alias ReactiveProxy.Proxy.HeaderUtils
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Settings
  require Ash.Query
  require Logger

  actions do
    action :search_http_proxy_logs, :map do
      description """
      Search HTTP proxy traffic logs with advanced filtering.

      REQUIRED: Either request_id, date range (date_from/date_to), or hours must be provided.

      Supports filtering by:
      - Request ID (string - exact match)
      - Date range (ISO 8601 format strings for date_from and date_to)
      - Hours (integer - convenience for "last N hours")
      - HTTP methods (array of strings like ["GET", "POST"])
      - Status codes (string like "200", "2xx", "4xx")
      - URL content, query string excluded (string, supports | for OR: "google|microsoft")
      - Query parameters (string, supports | for OR)
      - Headers content (string, supports | for OR)
      - Body content (string, supports | for OR)
      - Response time ranges (integers in milliseconds)
      - Body size filters (strings like ">100KB", "<1MB")
      - Client protocol (string like "HTTP/1.1" or "HTTP/2")
      - Termination (string: "completed" | "client_aborted" | "upstream_aborted" |
        "proxy_refused" | "proxy_error" | "terminated" (any of the four); rows recorded before terminations
        existed count as delivered)
      - All fields search (string, supports | for OR - case-insensitive substring match over
        method, URL, request and response headers, and request and response text bodies)
      """

      argument :methods, {:array, :string} do
        description "Filter by HTTP methods (e.g., ['GET', 'POST'])"
        default []
      end

      argument :status, :string do
        description "Filter by status code or range (e.g., '200', '2xx', '4xx')"
      end

      argument :url_contains, :string do
        description "Filter by URL content, ignoring the query string; use query_params_contain for that (supports | for OR: 'google|microsoft')"
      end

      argument :query_params_contain, :string do
        description "Filter by query parameters (supports | for OR)"
      end

      argument :headers_contain, :string do
        description "Filter by headers content (supports | for OR)"
      end

      argument :body_contains, :string do
        description "Filter by body content (supports | for OR)"
      end

      argument :all, :string do
        description "Case-insensitive substring match over method, URL, request and response headers, and request and response text bodies (supports | for OR)"
      end

      argument :request_id, :string do
        description "Filter by specific request ID"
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

      argument :client_protocol, :string do
        description "Filter by client protocol (e.g., 'HTTP/1.1', 'HTTP/2')"
      end

      argument :termination, :string do
        description "Filter by how the exchange ended: 'delivered' (includes rows recorded " <>
                      "before terminations existed), 'client_aborted', 'upstream_aborted', " <>
                      "'proxy_refused', 'proxy_error', or 'terminated' (any of the four)"
      end

      argument :hours, :integer do
        description "Convenience: filter to last N hours (alternative to date_from/date_to)"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        with :ok <- QueryGuards.validate_bounded_query(input.arguments, [:request_id]) do
          try do
            # Get the actor and tenant from the context
            actor = Map.get(context, :actor)
            tenant_id = context.tenant

            # Build the query with filters and scan cap
            query = build_filtered_query(input.arguments, tenant_id)

            # Execute the query with tenant context
            read_opts =
              if tenant_id do
                [actor: actor, tenant: tenant_id]
              else
                [actor: ReactiveProxy.SystemActor.new()]
              end

            case Ash.read(query, read_opts) do
              {:ok, logs} ->
                # Transform to response format
                results = format_results(logs, tenant_id)
                {:ok, %{logs: results, count: length(results)}}

              {:error, error} ->
                Logger.error("Failed to fetch HTTP logs: #{inspect(error)}")
                {:error, "Failed to fetch HTTP logs: #{inspect(error)}"}
            end
          rescue
            error ->
              Logger.error("Error in search_http_proxy_logs: #{Exception.message(error)}")
              {:error, "Error processing request: #{Exception.message(error)}"}
          end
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
        description "Optional relative file path, resolved inside the server's MCP export directory, " <>
                      "to save the body content to instead of returning it. Absolute paths and `..` are rejected."

        allow_nil? true
      end

      run fn input, context ->
        require Logger
        alias ReactiveProxy.BodyStorage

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
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(HttpExchange, exchange_id, read_opts) do
            {:ok, nil} ->
              {:error, "Exchange not found"}

            {:ok, exchange} ->
              # Get the body based on type
              body_type_atom = String.to_existing_atom(body_type)

              if save_to_file do
                # Save to file mode
                save_body_to_file(exchange, body_type_atom, save_to_file, tenant_id)
              else
                # Return via MCP mode
                retrieve_and_format_body(exchange, body_type_atom, tenant_id)
              end

            {:error, error} ->
              Logger.error("Failed to fetch exchange #{exchange_id}: #{inspect(error)}")
              {:error, "Failed to fetch exchange: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_http_exchange_body: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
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
  # Bomb-safe ceiling when decompressing stored bodies before masking (same
  # cap as the replay modal's display decompression)
  @max_decompressed_body_bytes 10_485_760

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end
  end

  # Build the Ash query with all filters applied using QueryBuilder
  defp build_filtered_query(arguments, tenant_id) do
    import Ash.Query
    alias ReactiveProxy.Search.QueryBuilder

    # Ensure limit is extracted properly
    limit = Map.get(arguments, :limit) || Map.get(arguments, "limit") || 100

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
        :termination,
        :all
      ]
      |> Enum.count(fn field ->
        val = arguments[field]
        val != nil and val != "" and val != []
      end)

    {from_date, to_date} =
      QueryGuards.apply_scan_cap(from_date, to_date, tenant_id, "http_exchanges", filter_count)

    HttpExchange
    |> QueryBuilder.gate_masked_search(tenant_id)
    |> apply_request_id_filter(arguments[:request_id])
    |> QueryBuilder.apply_date_range_filter(from_date, to_date)
    |> sort(id: :desc)
    |> limit(limit)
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
    |> QueryBuilder.apply_termination_filter(arguments[:termination])
    |> QueryBuilder.apply_all_filter(arguments[:all])
  end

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
    alias ReactiveProxy.Search.QueryBuilder

    case QueryBuilder.parse_datetime(date_str) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  # Format results for MCP response
  defp format_results(exchanges, tenant_id) do
    Enum.map(exchanges, fn exchange ->
      # Get masked data
      masked_headers = DataMasker.mask_headers(exchange.request_headers, tenant_id)
      masked_query_params = DataMasker.mask_query_params(exchange.query_params, tenant_id)

      # Build base request data
      result = %{
        id: exchange.id,
        timestamp: exchange.requested_at,
        method: exchange.method,
        # The screen shows no query string; MCP returns it with the values of
        # masked params replaced, as `headers` and `query_params` are.
        url: DataMasker.mask_url_query(exchange.url, tenant_id),
        headers: masked_headers,
        query_params: masked_query_params,
        client_ip: exchange.client_ip,
        client_protocol: exchange.client_protocol,
        user_agent: exchange.user_agent
      }

      # Feature 038: who ended the exchange, where, why, and the delivered /
      # advertised byte pair — omitted when NULL (rows recorded before the
      # feature), atoms rendered as strings.
      result = put_termination_fields(result, exchange)

      # Add request body info if present
      result =
        if exchange.request_body_size && exchange.request_body_size > 0 do
          Map.merge(result, %{
            request_body: get_body_summary_for_exchange(exchange, :request, tenant_id),
            request_body_size: exchange.request_body_size,
            request_content_type: exchange.request_content_type,
            request_body_info: get_body_info(exchange, :request)
          })
        else
          result
        end

      # Add response if present (status_code indicates we have a response)
      if exchange.status_code do
        masked_response_headers = DataMasker.mask_headers(exchange.response_headers, tenant_id)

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
              response_body: get_body_summary_for_exchange(exchange, :response, tenant_id),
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
  defp get_body_summary_for_exchange(exchange, type, tenant_id) do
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
        |> DataMasker.mask_body(tenant_id)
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
  defp retrieve_and_format_body(exchange, body_type, tenant_id) do
    body_fields = extract_body_fields(exchange, body_type)

    if body_fields.body_size == 0 || body_fields.body_size == nil do
      {:error, "No #{body_type} body available for this exchange"}
    else
      storage_result = build_storage_result(body_fields)

      with {:ok, body_content} <- retrieve_body_content(storage_result),
           {:ok, body_content, _decompressed?} <-
             prepare_body_for_egress(body_content, body_fields, tenant_id) do
        format_body_for_mcp(
          body_content,
          body_fields.content_type,
          body_fields.body_size,
          body_fields.storage_type,
          body_fields.is_truncated,
          tenant_id
        )
      end
    end
  end

  # Save body content directly to a file, bypassing MCP size limits
  defp save_body_to_file(exchange, body_type, requested_path, tenant_id) do
    require Logger
    alias ReactiveProxy.BodyStorage

    body_fields = extract_body_fields(exchange, body_type)

    if body_fields.body_size == 0 || body_fields.body_size == nil do
      {:error, "No #{body_type} body available for this exchange"}
    else
      storage_result = build_storage_result(body_fields)

      with {:ok, file_path} <- resolve_export_path(requested_path),
           {:ok, body_content} <- retrieve_body_content(storage_result),
           {:ok, body_content, decompressed?} <-
             prepare_body_for_egress(body_content, body_fields, tenant_id),
           {body_content, masked?} = mask_text_body_content(body_content, body_fields, tenant_id),
           :ok <- ensure_directory_exists(file_path),
           :ok <- write_body_file(file_path, body_content, body_type, body_fields.body_size) do
        {:ok,
         build_save_success_result(file_path, body_fields, body_content, masked?, decompressed?)}
      end
    end
  end

  # `save_to_file` comes from the MCP client, so it is untrusted: an absolute
  # path or a `../` escape would let a caller overwrite any file the node can
  # write (API key files, seeds, config). Confine it to the export root.
  defp resolve_export_path(requested_path) do
    require Logger

    root = mcp_export_dir()

    case Path.safe_relative(requested_path, root) do
      {:ok, relative} ->
        {:ok, Path.join(root, relative)}

      :error ->
        Logger.error("Refusing MCP body export outside #{root}: #{inspect(requested_path)}")

        {:error,
         "save_to_file must be a relative path inside the export directory (#{root}) — " <>
           "absolute paths and `..` segments are rejected"}
    end
  end

  # Expanded, like BodyStorage.storage_root/0: the configured value is relative
  # by default, and an unexpanded root would resolve against whatever cwd the
  # release happens to launch with rather than a fixed directory.
  defp mcp_export_dir do
    (Application.get_env(:reactive_proxy, :storage_paths, [])[:mcp_export_dir] ||
       "priv/mcp_exports")
    |> Path.expand()
  end

  # Saved files leave the server like any MCP response — mask text bodies per
  # the tenant's mask_body_patterns; binary bodies are best-effort (unmasked).
  # Returns {content, masked?} where masked? means the masking actually
  # changed the content.
  defp mask_text_body_content(body_content, body_fields, tenant_id) do
    if ReactiveProxy.BodyStorage.is_binary_content?(body_content, body_fields.content_type || "") do
      {body_content, false}
    else
      masked = DataMasker.mask_body(body_content, tenant_id)
      {masked, masked != body_content}
    end
  end

  # The stored bytes are compressed at rest only when the exchange carries a
  # non-identity content-encoding AND the recorder did not decompress before
  # storage (tenant disabled decompression, the bomb cap was exceeded, or the
  # encoding was unknown).
  defp stored_content_encoding(%{decompressed: true}), do: "identity"

  defp stored_content_encoding(%{headers: headers}) do
    headers
    |> HeaderUtils.get_header_case_insensitive("content-encoding")
    |> Compression.normalize_encoding()
  end

  # Regex masking is blind to compressed bytes: patterns match nothing while
  # the secrets stay gunzip-recoverable. Decompress (bomb-capped) before any
  # classification or masking. When the bytes can't be decompressed and the
  # tenant has mask patterns configured, refuse rather than leak; with no
  # patterns configured there is nothing to mask and the raw bytes pass
  # through.
  defp prepare_body_for_egress(body_content, body_fields, tenant_id) do
    case stored_content_encoding(body_fields) do
      "identity" ->
        {:ok, body_content, false}

      encoding ->
        case Compression.decompress_capped(body_content, encoding, @max_decompressed_body_bytes) do
          {:ok, decompressed} ->
            {:ok, decompressed, true}

          {:error, reason} ->
            if Settings.get_mask_body_patterns(tenant_id) == [] do
              Logger.warning(
                "Cannot decompress #{encoding} body for MCP egress (#{inspect(reason)}); " <>
                  "no mask patterns configured, passing the stored bytes through"
              )

              {:ok, body_content, false}
            else
              Logger.error(
                "Refusing MCP body egress: #{encoding} body cannot be decompressed " <>
                  "(#{inspect(reason)}) so the tenant's mask_body_patterns cannot be applied"
              )

              {:error,
               "Body is stored #{encoding}-compressed and cannot be decompressed, " <>
                 "so masking cannot be applied"}
            end
        end
    end
  end

  defp extract_body_fields(exchange, :request) do
    %{
      text_body: exchange.request_text_body,
      binary_body: exchange.request_binary_body,
      storage_file_path: exchange.request_body_file_path,
      content_type: exchange.request_content_type,
      body_size: exchange.request_body_size,
      storage_type: exchange.request_storage_type,
      is_truncated: exchange.request_is_truncated,
      headers: exchange.request_headers,
      decompressed: exchange.request_body_decompressed
    }
  end

  defp extract_body_fields(exchange, :response) do
    %{
      text_body: exchange.response_text_body,
      binary_body: exchange.response_binary_body,
      storage_file_path: exchange.response_body_file_path,
      content_type: exchange.response_content_type,
      body_size: exchange.response_body_size,
      storage_type: exchange.response_storage_type,
      is_truncated: exchange.response_is_truncated,
      headers: exchange.response_headers,
      decompressed: exchange.response_body_decompressed
    }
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
    alias ReactiveProxy.BodyStorage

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

    case File.write(file_path, body_content) do
      :ok ->
        Logger.info("Saved #{body_type} body (#{body_size} bytes) to #{file_path}")
        :ok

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
  # Text bodies are masked per the tenant's mask_body_patterns before they
  # leave the server — same display-time rule as the exchange UI. Binary
  # bodies are best-effort (returned unmasked, like the UI's hex preview).
  defp format_body_for_mcp(
         body_content,
         content_type,
         original_size,
         storage_type,
         was_truncated_at_storage,
         tenant_id
       ) do
    alias ReactiveProxy.BodyStorage

    # Determine if content is binary
    is_binary_content = BodyStorage.is_binary_content?(body_content, content_type || "")

    body_content =
      if is_binary_content, do: body_content, else: DataMasker.mask_body(body_content, tenant_id)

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
