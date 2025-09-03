defmodule ReactiveProxy.DataMasker do
  @moduledoc """
  Utilities for masking data in headers, query parameters, and request/response bodies based on user settings.
  """

  @mask_value "**********"

  @doc """
  Get the current settings for data masking from cache.
  Returns empty lists if no settings are configured.
  Accepts an optional tenant_id for multi-tenant support.
  """
  def get_settings(tenant_id \\ nil) do
    # Get settings from cache instead of database
    ReactiveProxy.SettingsCache.get_settings(tenant_id)
  end

  @doc """
  Mask headers based on current settings.

  ## Examples
      
      iex> headers = %{"authorization" => "Bearer token123", "user-agent" => "Chrome"}
      iex> ReactiveProxy.DataMasker.mask_headers(headers)
      %{"authorization" => "**********", "user-agent" => "Chrome"}
  """
  def mask_headers(headers, tenant_id \\ nil)

  def mask_headers(headers, tenant_id) when is_map(headers) do
    settings = get_settings(tenant_id)
    mask_headers_list = Map.get(settings, :mask_headers, [])
    mask_map_values(headers, mask_headers_list)
  end

  def mask_headers(headers, _tenant_id), do: headers

  @doc """
  Mask query parameters based on current settings.

  ## Examples
      
      iex> query_params = %{"token" => "abc123", "search" => "elixir"}
      iex> ReactiveProxy.DataMasker.mask_query_params(query_params)
      %{"token" => "**********", "search" => "elixir"}
  """
  def mask_query_params(query_params, tenant_id \\ nil)

  def mask_query_params(query_params, tenant_id) when is_map(query_params) do
    settings = get_settings(tenant_id)
    mask_query_params_list = Map.get(settings, :mask_query_params, [])
    mask_map_values(query_params, mask_query_params_list)
  end

  def mask_query_params(query_params, _tenant_id), do: query_params

  @doc """
  Mask headers in a specific map based on provided mask field list.
  This is useful when you want to use custom settings instead of the global ones.
  """
  def mask_headers_with_list(headers, mask_headers) when is_map(headers) do
    mask_map_values(headers, mask_headers)
  end

  def mask_headers_with_list(headers, _mask_headers), do: headers

  @doc """
  Mask query parameters in a specific map based on provided mask field list.
  This is useful when you want to use custom settings instead of the global ones.
  """
  def mask_query_params_with_list(query_params, mask_params) when is_map(query_params) do
    mask_map_values(query_params, mask_params)
  end

  def mask_query_params_with_list(query_params, _mask_params), do: query_params

  # Private helper functions

  defp mask_map_values(data_map, mask_keys) when is_map(data_map) and is_list(mask_keys) do
    # Normalize mask keys to lowercase for case-insensitive comparison
    normalized_mask_keys = Enum.map(mask_keys, &String.downcase/1)

    Enum.reduce(data_map, %{}, fn {key, value}, acc ->
      key_str = to_string(key)
      normalized_key = String.downcase(key_str)

      masked_value =
        if normalized_key in normalized_mask_keys do
          @mask_value
        else
          value
        end

      Map.put(acc, key, masked_value)
    end)
  end

  defp mask_map_values(data_map, _mask_keys), do: data_map

  # Helper function for masking map values with empty strings for search filtering
  defp mask_map_values_with_empty_strings(data_map, mask_keys)
       when is_map(data_map) and is_list(mask_keys) do
    # Normalize mask keys to lowercase for case-insensitive comparison
    normalized_mask_keys = Enum.map(mask_keys, &String.downcase/1)

    Enum.reduce(data_map, %{}, fn {key, value}, acc ->
      key_str = to_string(key)
      normalized_key = String.downcase(key_str)

      masked_value =
        if normalized_key in normalized_mask_keys do
          # Use empty string instead of @mask_value for search filtering
          ""
        else
          value
        end

      Map.put(acc, key, masked_value)
    end)
  end

  defp mask_map_values_with_empty_strings(data_map, _mask_keys), do: data_map

  @doc """
  Check if a given field name should be masked.
  Case-insensitive comparison.
  """
  def is_masked_header?(header_name, settings \\ nil) do
    actual_settings = settings || get_settings()
    normalized_header = String.downcase(to_string(header_name))

    Enum.any?(actual_settings.mask_headers, fn mask_header ->
      String.downcase(mask_header) == normalized_header
    end)
  end

  @doc """
  Check if a given query parameter name should be masked.
  Case-insensitive comparison.
  """
  def is_masked_query_param?(param_name, settings \\ nil) do
    actual_settings = settings || get_settings()
    normalized_param = String.downcase(to_string(param_name))

    Enum.any?(actual_settings.mask_query_params, fn mask_param ->
      String.downcase(mask_param) == normalized_param
    end)
  end

  @doc """
  Mask data in request/response bodies based on regex patterns.

  ## Examples
      
      iex> body = "grant_type=client_credentials&client_secret=abc123&scope=read"
      iex> ReactiveProxy.DataMasker.mask_body(body)
      "grant_type=client_credentials&client_secret=**********&scope=read"
  """
  def mask_body(body, tenant_id \\ nil)

  def mask_body(body, tenant_id) when is_binary(body) do
    settings = get_settings(tenant_id)
    mask_patterns = Map.get(settings, :mask_body_patterns, [])
    mask_body_with_patterns(body, mask_patterns)
  end

  def mask_body(body, _tenant_id), do: body

  @doc """
  Mask data in body content using specific regex patterns, replacing with empty strings for search.
  This prevents searching on sensitive values by removing them entirely from search text.
  """
  def mask_body_with_empty_strings(body, patterns) when is_binary(body) and is_list(patterns) do
    Enum.reduce(patterns, body, fn pattern, acc_body ->
      apply_regex_pattern_with_empty_replacement(acc_body, pattern)
    end)
  end

  def mask_body_with_empty_strings(body, _patterns), do: body

  @doc """
  Mask data in body content using specific regex patterns.
  This is useful when you want to use custom patterns instead of the global ones.

  ## Examples
      
      iex> body = "{\\"password\\": \\"secret123\\", \\"username\\": \\"john\\"}"
      iex> patterns = ["\\"password\\":\\s*\\"[^\\"]*\\""]
      iex> ReactiveProxy.DataMasker.mask_body_with_patterns(body, patterns)
      "{\\"password\\": \\"**********\\", \\"username\\": \\"john\\"}"
  """
  def mask_body_with_patterns(body, patterns) when is_binary(body) and is_list(patterns) do
    Enum.reduce(patterns, body, fn pattern, acc_body ->
      apply_regex_pattern(acc_body, pattern)
    end)
  end

  def mask_body_with_patterns(body, _patterns), do: body

  @doc """
  Check if a given body content contains data that should be masked based on current patterns.
  """
  def body_contains_masked_data?(body) when is_binary(body) do
    settings = get_settings()
    mask_patterns = Map.get(settings, :mask_body_patterns, [])
    body_contains_masked_data_with_patterns?(body, mask_patterns)
  end

  def body_contains_masked_data?(_body), do: false

  @doc """
  Check if a given body content contains data that should be masked based on specific patterns.
  """
  def body_contains_masked_data_with_patterns?(body, patterns)
      when is_binary(body) and is_list(patterns) do
    Enum.any?(patterns, fn pattern ->
      case compile_regex_pattern(pattern) do
        {:ok, regex} -> Regex.match?(regex, body)
        {:error, _} -> false
      end
    end)
  end

  def body_contains_masked_data_with_patterns?(_body, _patterns), do: false

  # Private helper functions for regex operations

  defp apply_regex_pattern(body, pattern) when is_binary(body) and is_binary(pattern) do
    case compile_regex_pattern(pattern) do
      {:ok, regex} ->
        Regex.replace(regex, body, fn match ->
          # Try to preserve the structure by only replacing the value part
          # This works for patterns like "key=value" or "key": "value"
          cond do
            # Handle key=value format (URL encoded)
            String.contains?(match, "=") ->
              [key, _value] = String.split(match, "=", parts: 2)
              "#{key}=#{@mask_value}"

            # Handle JSON format "key": "value"
            String.contains?(match, ":") ->
              case String.split(match, ":", parts: 2) do
                [key, _value] -> "#{String.trim(key)}: \"#{@mask_value}\""
                _ -> @mask_value
              end

            # Default case - replace entire match
            true ->
              @mask_value
          end
        end)

      {:error, _reason} ->
        # If regex compilation fails, return body unchanged
        body
    end
  end

  defp apply_regex_pattern(body, _pattern), do: body

  # Replace sensitive data with empty strings for search filtering
  defp apply_regex_pattern_with_empty_replacement(body, pattern)
       when is_binary(body) and is_binary(pattern) do
    case compile_regex_pattern(pattern) do
      {:ok, regex} ->
        Regex.replace(regex, body, fn match ->
          # Replace with empty strings, preserving structure when possible
          cond do
            # Handle key=value format (URL encoded) - keep key but empty value
            String.contains?(match, "=") ->
              [key, _value] = String.split(match, "=", parts: 2)
              "#{key}="

            # Handle JSON format "key": "value" - keep key but empty value
            String.contains?(match, ":") ->
              case String.split(match, ":", parts: 2) do
                [key, _value] -> "#{String.trim(key)}: \"\""
                _ -> ""
              end

            # Default case - replace entire match with empty string
            true ->
              ""
          end
        end)

      {:error, _reason} ->
        # If regex compilation fails, return body unchanged
        body
    end
  end

  defp apply_regex_pattern_with_empty_replacement(body, _pattern), do: body

  defp compile_regex_pattern(pattern) when is_binary(pattern) do
    try do
      {:ok, Regex.compile!(pattern)}
    rescue
      _error -> {:error, :invalid_regex}
    end
  end

  @doc """
  Conditionally mask headers for search/filter operations based on settings.
  If allow_filter_on_masked_data is true, returns original data.
  If false, returns headers with sensitive values replaced with empty strings to prevent searching.
  """
  def mask_headers_for_search(headers) when is_map(headers) do
    settings = get_settings()

    if Map.get(settings, :allow_filter_on_masked_data, false) do
      # Return original data for searching
      headers
    else
      # Replace with empty strings for search
      mask_headers = Map.get(settings, :mask_headers, [])
      mask_map_values_with_empty_strings(headers, mask_headers)
    end
  end

  def mask_headers_for_search(headers), do: headers

  @doc """
  Conditionally mask query parameters for search/filter operations based on settings.
  If allow_filter_on_masked_data is true, returns original data.
  If false, returns query params with sensitive values replaced with empty strings to prevent searching.
  """
  def mask_query_params_for_search(query_params) when is_map(query_params) do
    settings = get_settings()

    if Map.get(settings, :allow_filter_on_masked_data, false) do
      # Return original data for searching
      query_params
    else
      # Replace with empty strings for search
      mask_query_params = Map.get(settings, :mask_query_params, [])
      mask_map_values_with_empty_strings(query_params, mask_query_params)
    end
  end

  def mask_query_params_for_search(query_params), do: query_params

  @doc """
  Conditionally mask body content for search/filter operations based on settings.
  If allow_filter_on_masked_data is true, returns original data.
  If false, returns body with sensitive values replaced with empty strings to prevent searching.
  """
  def mask_body_for_search(body) when is_binary(body) do
    settings = get_settings()

    if Map.get(settings, :allow_filter_on_masked_data, false) do
      # Return original data for searching
      body
    else
      # Replace with empty strings for search
      mask_body_patterns = Map.get(settings, :mask_body_patterns, [])
      mask_body_with_empty_strings(body, mask_body_patterns)
    end
  end

  def mask_body_for_search(body), do: body

  @doc """
  Get whether filtering on masked data is allowed based on current settings.
  """
  def allow_filter_on_masked_data? do
    settings = get_settings()
    Map.get(settings, :allow_filter_on_masked_data, false)
  end

  @doc """
  Get the mask value used for masked data.
  """
  def mask_value, do: @mask_value

  @doc """
  Mask body content for records with new body storage structure.
  Only masks text_body - ignores binary_body and file-stored bodies.
  """
  def mask_record_body(record) when is_map(record) do
    case record.storage_type do
      :inline_text when is_binary(record.text_body) ->
        settings = get_settings()
        mask_patterns = Map.get(settings, :mask_body_patterns, [])
        masked_body = mask_body_with_patterns(record.text_body, mask_patterns)
        %{record | text_body: masked_body}

      _ ->
        # Don't mask binary bodies or file-stored bodies
        record
    end
  end

  def mask_record_body(record), do: record

  @doc """
  Get displayable body content for UI, handling all storage types.
  Applies masking for inline text bodies only.
  Accepts an optional tenant_id for multi-tenant support.
  Accepts an optional body_type to specify which body content to retrieve
  (for HttpExchange records that have both request and response bodies).
  """
  def get_displayable_body_content(record, tenant_id, body_type)

  def get_displayable_body_content(record, tenant_id, body_type) when is_map(record) do
    try do
      # Determine which storage type field to check based on body_type
      storage_type_field =
        cond do
          body_type == "request" -> :request_storage_type
          body_type == "response" -> :response_storage_type
          # fallback for legacy records
          true -> :storage_type
        end

      case Map.get(record, storage_type_field) do
        :inline_text ->
          # Determine which text body field to use based on body_type
          text_body =
            cond do
              body_type == "request" && Map.has_key?(record, :request_text_body) ->
                Map.get(record, :request_text_body)

              body_type == "response" && Map.has_key?(record, :response_text_body) ->
                Map.get(record, :response_text_body)

              true ->
                # Fallback to generic text_body for legacy support
                Map.get(record, :text_body)
            end

          if is_binary(text_body) do
            settings = get_settings(tenant_id)
            mask_patterns = Map.get(settings, :mask_body_patterns, [])
            masked_body = mask_body_with_patterns(text_body, mask_patterns)
            {:ok, :text, masked_body}
          else
            {:ok, :empty, ""}
          end

        :inline_binary ->
          # Determine which binary body field to use based on body_type
          binary_body =
            cond do
              body_type == "request" && Map.has_key?(record, :request_binary_body) ->
                Map.get(record, :request_binary_body)

              body_type == "response" && Map.has_key?(record, :response_binary_body) ->
                Map.get(record, :response_binary_body)

              true ->
                # Fallback to generic binary_body for legacy support
                Map.get(record, :binary_body)
            end

          if is_binary(binary_body) do
            # Determine which content type field to use based on body_type
            content_type_field =
              cond do
                body_type == "request" -> :request_content_type
                body_type == "response" -> :response_content_type
                # fallback
                true -> :content_type
              end

            content_type = Map.get(record, content_type_field, "application/octet-stream")
            preview = ReactiveProxy.BodyStorage.create_preview(binary_body, content_type)
            {:ok, :binary, preview}
          else
            {:ok, :empty, ""}
          end

        :file ->
          # Determine which file path field to use based on body_type
          file_path_field =
            cond do
              body_type == "request" -> :request_body_file_path
              body_type == "response" -> :response_body_file_path
              # fallback
              true -> :body_file_path
            end

          body_file_path = Map.get(record, file_path_field)

          if is_binary(body_file_path) do
            case ReactiveProxy.BodyStorage.retrieve_body(%{
                   storage_type: :file,
                   file_path: body_file_path
                 }) do
              {:ok, content} ->
                # Use the same content type field logic as above
                content_type_field =
                  cond do
                    body_type == "request" -> :request_content_type
                    body_type == "response" -> :response_content_type
                    # fallback
                    true -> :content_type
                  end

                content_type = Map.get(record, content_type_field, "application/octet-stream")

                if ReactiveProxy.BodyStorage.is_binary_content?(content, content_type) do
                  preview = ReactiveProxy.BodyStorage.create_preview(content, content_type)
                  {:ok, :binary, preview}
                else
                  # For large text files, show preview only (don't mask due to performance)
                  preview = ReactiveProxy.BodyStorage.create_preview(content, content_type)
                  {:ok, :text, preview}
                end

              {:error, reason} ->
                {:error, reason}
            end
          else
            {:ok, :empty, ""}
          end

        _ ->
          {:ok, :empty, ""}
      end
    rescue
      error ->
        require Logger

        Logger.error(
          "Error displaying body content: #{inspect(error)}, record: #{inspect(record, limit: :infinity)}"
        )

        {:error, :display_error}
    end
  end

  # Backward-compatible version with 2 parameters
  def get_displayable_body_content(record, tenant_id) when is_map(record) do
    get_displayable_body_content(record, tenant_id, nil)
  end

  def get_displayable_body_content(_, _), do: {:ok, :empty, ""}

  @doc """
  Check if body content contains masked data for the new storage structure.
  Only checks text_body content - binary and file storage are not checked for performance.
  """
  def record_body_contains_masked_data?(record) when is_map(record) do
    case record.storage_type do
      :inline_text when is_binary(record.text_body) ->
        body_contains_masked_data?(record.text_body)

      _ ->
        # Don't check binary bodies or file-stored bodies for masked data
        false
    end
  end

  def record_body_contains_masked_data?(_), do: false

  @doc """
  Get body content for search filtering with the new storage structure.
  For performance, file-stored bodies are limited to first 64KB for search.
  """
  def get_body_for_search(record, tenant_id \\ nil)

  def get_body_for_search(record, tenant_id) when is_map(record) do
    settings = get_settings(tenant_id)

    case record.storage_type do
      :inline_text when is_binary(record.text_body) ->
        if settings.allow_filter_on_masked_data do
          record.text_body
        else
          mask_body_with_empty_strings(record.text_body, settings.mask_body_patterns)
        end

      :file when is_binary(record.body_file_path) ->
        # For file-stored bodies, read first 64KB for search to balance performance vs searchability
        case get_file_content_for_search(record.body_file_path, record.content_type) do
          {:ok, content} ->
            if settings.allow_filter_on_masked_data do
              content
            else
              mask_body_with_empty_strings(content, settings.mask_body_patterns)
            end

          {:error, _} ->
            # If file can't be read, exclude from search
            ""
        end

      _ ->
        # Don't include binary bodies in search for performance
        ""
    end
  end

  def get_body_for_search(_, _), do: ""

  # Read a portion of file content for search purposes.
  # Only reads first 64KB and only if content appears to be text.
  @spec get_file_content_for_search(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  defp get_file_content_for_search(file_path, content_type) do
    # Only search text-based content types
    if is_text_content_type?(content_type) do
      # Read first 64KB for search performance
      search_limit = 64 * 1024

      case File.open(file_path, [:read, :binary]) do
        {:ok, file} ->
          try do
            case IO.binread(file, search_limit) do
              :eof -> {:ok, ""}
              {:error, reason} -> {:error, reason}
              content when is_binary(content) -> {:ok, content}
            end
          after
            File.close(file)
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      # Don't search binary content
      {:error, :binary_content}
    end
  end

  # Check if content type represents text content
  defp is_text_content_type?(content_type) when is_binary(content_type) do
    content_type = String.downcase(content_type)

    Enum.any?(
      [
        "text/",
        "application/json",
        "application/xml",
        "application/javascript",
        "application/x-www-form-urlencoded"
      ],
      &String.contains?(content_type, &1)
    )
  end

  defp is_text_content_type?(_), do: false

  @doc """
  Helper to check if a record has any body content.
  """
  def record_has_body?(record) when is_map(record) do
    case Map.get(record, :storage_type) do
      :inline_text ->
        is_binary(Map.get(record, :text_body)) and byte_size(Map.get(record, :text_body, "")) > 0

      :inline_binary ->
        is_binary(Map.get(record, :binary_body)) and
          byte_size(Map.get(record, :binary_body, "")) > 0

      :file ->
        is_binary(Map.get(record, :body_file_path)) and (Map.get(record, :body_size, 0) || 0) > 0

      _ ->
        false
    end
  end

  def record_has_body?(_), do: false
end
