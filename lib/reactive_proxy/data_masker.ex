defmodule ReactiveProxy.DataMasker do
  @moduledoc """
  Utilities for masking data in headers, query parameters, and request/response bodies based on user settings.
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Settings

  @mask_value Settings.default_mask_value()

  @doc """
  Mask headers based on current settings.

  ## Examples

      iex> headers = %{"authorization" => "Bearer token123", "user-agent" => "Chrome"}
      iex> ReactiveProxy.DataMasker.mask_headers(headers)
      %{"authorization" => "**********", "user-agent" => "Chrome"}
  """
  def mask_headers(headers, tenant_id \\ nil)

  def mask_headers(headers, tenant_id) when is_map(headers) do
    mask_headers_list = Settings.get_mask_headers(tenant_id)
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
    mask_query_params_list = Settings.get_mask_query_params(tenant_id)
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
  Mask data in request/response bodies based on regex patterns.

  ## Examples

      iex> body = "grant_type=client_credentials&client_secret=abc123&scope=read"
      iex> ReactiveProxy.DataMasker.mask_body(body)
      "grant_type=client_credentials&client_secret=**********&scope=read"
  """
  def mask_body(body, tenant_id \\ nil)

  def mask_body(body, tenant_id) when is_binary(body) do
    mask_patterns = Settings.get_mask_body_patterns(tenant_id)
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
    mask_patterns = Settings.get_mask_body_patterns()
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
        {:ok, regex} ->
          Regex.match?(regex, body)

        {:error, reason} ->
          Logger.warning(
            "[DataMasker] Mask regex failed to compile; contains-masked-data check " <>
              "skipped for pattern=#{inspect(pattern)}, reason=#{inspect(reason)}"
          )

          false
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

      {:error, reason} ->
        # SECURITY: a bad mask pattern means the body is stored UNMASKED.
        # Never let this fail silently — surface it so operators can fix the pattern.
        Logger.warning(
          "[DataMasker] Mask regex failed to compile; body stored UNMASKED. " <>
            "pattern=#{inspect(pattern)}, reason=#{inspect(reason)}"
        )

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

      {:error, reason} ->
        # SECURITY: a bad mask pattern means sensitive values stay searchable.
        Logger.warning(
          "[DataMasker] Mask regex failed to compile; body left unmasked for search. " <>
            "pattern=#{inspect(pattern)}, reason=#{inspect(reason)}"
        )

        body
    end
  end

  defp apply_regex_pattern_with_empty_replacement(body, _pattern), do: body

  defp compile_regex_pattern(pattern) when is_binary(pattern) do
    Regex.compile(pattern)
  end

  @doc """
  Conditionally mask headers for search/filter operations based on settings.
  If allow_filter_on_masked_data is true, returns original data.
  If false, returns headers with sensitive values replaced with empty strings to prevent searching.
  """
  def mask_headers_for_search(headers, tenant_id \\ nil)

  def mask_headers_for_search(headers, tenant_id) when is_map(headers) do
    if Settings.get_allow_filter_on_masked_data(tenant_id) do
      # Return original data for searching
      headers
    else
      # Replace with empty strings for search
      mask_headers = Settings.get_mask_headers(tenant_id)
      mask_map_values_with_empty_strings(headers, mask_headers)
    end
  end

  def mask_headers_for_search(headers, _tenant_id), do: headers

  @doc """
  Conditionally mask query parameters for search/filter operations based on settings.
  If allow_filter_on_masked_data is true, returns original data.
  If false, returns query params with sensitive values replaced with empty strings to prevent searching.
  """
  def mask_query_params_for_search(query_params, tenant_id \\ nil)

  def mask_query_params_for_search(query_params, tenant_id) when is_map(query_params) do
    if Settings.get_allow_filter_on_masked_data(tenant_id) do
      # Return original data for searching
      query_params
    else
      # Replace with empty strings for search
      mask_query_params = Settings.get_mask_query_params(tenant_id)
      mask_map_values_with_empty_strings(query_params, mask_query_params)
    end
  end

  def mask_query_params_for_search(query_params, _tenant_id), do: query_params

  @doc """
  Conditionally mask body content for search/filter operations based on settings.
  If allow_filter_on_masked_data is true, returns original data.
  If false, returns body with sensitive values replaced with empty strings to prevent searching.
  """
  def mask_body_for_search(body) when is_binary(body) do
    if Settings.get_allow_filter_on_masked_data() do
      # Return original data for searching
      body
    else
      # Replace with empty strings for search
      mask_body_patterns = Settings.get_mask_body_patterns()
      mask_body_with_empty_strings(body, mask_body_patterns)
    end
  end

  def mask_body_for_search(body), do: body

  @doc """
  Get the mask value used for masked data.
  """
  def mask_value, do: @mask_value

  # Common patterns for sensitive header/query param names.
  # These are checked case-insensitively.
  @sensitive_patterns [
    "secret",
    "password",
    "passwd",
    "token",
    "api_key",
    "apikey",
    "api-key",
    "auth",
    "authorization",
    "bearer",
    "credential",
    "private",
    "access_key",
    "accesskey",
    "session",
    "cookie",
    "jwt",
    "x-api-key",
    "x-auth",
    "x-token",
    "client_secret",
    "client-secret"
  ]

  @doc """
  Check if a header or query param key name is considered sensitive.
  A key is sensitive if:
  1. It matches any pattern in the configured mask_headers/mask_query_params list, OR
  2. It contains any common sensitive pattern (secret, password, token, etc.)

  ## Examples

      iex> ReactiveProxy.DataMasker.sensitive_key?("client-secret")
      true
      iex> ReactiveProxy.DataMasker.sensitive_key?("Authorization")
      true
      iex> ReactiveProxy.DataMasker.sensitive_key?("Content-Type")
      false
  """
  def sensitive_key?(key, tenant_id \\ nil)

  def sensitive_key?(key, tenant_id) when is_binary(key) do
    normalized_key = String.downcase(key)

    # First check built-in sensitive patterns (always checked)
    matches_pattern =
      Enum.any?(@sensitive_patterns, fn pattern ->
        String.contains?(normalized_key, pattern)
      end)

    if matches_pattern do
      true
    else
      # Only check configured mask lists if we have a valid tenant_id
      if tenant_id do
        mask_headers = Settings.get_mask_headers(tenant_id)
        mask_query_params = Settings.get_mask_query_params(tenant_id)
        configured_keys = Enum.map(mask_headers ++ mask_query_params, &String.downcase/1)
        normalized_key in configured_keys
      else
        false
      end
    end
  end

  def sensitive_key?(_, _), do: false

  @doc """
  Check if a specific header key should be masked (either configured or matches patterns).
  """
  def header_should_mask?(header_name, tenant_id \\ nil) do
    sensitive_key?(header_name, tenant_id)
  end

  @doc """
  Check if a specific query param key should be masked (either configured or matches patterns).
  """
  def query_param_should_mask?(param_name, tenant_id \\ nil) do
    sensitive_key?(param_name, tenant_id)
  end

  @doc """
  Whether a header / query-param key should be masked in the UI based on the
  TENANT'S configured mask list only (case-insensitive) — the built-in
  always-on sensitive-key patterns are intentionally NOT applied. `masking_enabled`
  gates whether the configured list applies at all.

  Shared by the exchange/search views (`HttpExchangeComponents`) and the replay
  modal so the display-masking rule lives in one place.

  ## Examples

      iex> ReactiveProxy.DataMasker.config_masked_key?("Cookie", true, ["cookie"])
      true
      iex> ReactiveProxy.DataMasker.config_masked_key?("Cookie", false, ["cookie"])
      false
      iex> ReactiveProxy.DataMasker.config_masked_key?("Accept", true, ["cookie"])
      false
  """
  def config_masked_key?(key, masking_enabled, mask_list)

  def config_masked_key?(key, true, mask_list) when is_binary(key) and is_list(mask_list) do
    downcased = String.downcase(key)
    Enum.any?(mask_list, fn m -> String.downcase(to_string(m)) == downcased end)
  end

  def config_masked_key?(_key, _masking_enabled, _mask_list), do: false

  @doc """
  Mask a single value if the key is sensitive.
  Returns the masked value or original value.
  """
  def maybe_mask_value(key, value, tenant_id \\ nil) do
    if sensitive_key?(key, tenant_id) do
      @mask_value
    else
      value
    end
  end

  @doc """
  Mask body content for records with new body storage structure.
  Only masks text_body - ignores binary_body and file-stored bodies.
  """
  def mask_record_body(record) when is_map(record) do
    case record.storage_type do
      :inline_text when is_binary(record.text_body) ->
        mask_patterns = Settings.get_mask_body_patterns()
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
    storage_type = get_storage_type(record, body_type)

    case storage_type do
      :inline_text -> handle_inline_text_body(record, tenant_id, body_type)
      :inline_binary -> handle_inline_binary_body(record, body_type)
      :file -> handle_file_body(record, body_type)
      _ -> {:ok, :empty, ""}
    end
  rescue
    error ->
      require Logger

      Logger.error(
        "Error displaying body content: #{inspect(error)}, record: #{inspect(record, limit: :infinity)}"
      )

      {:error, :display_error}
  end

  def get_displayable_body_content(_, _, _), do: {:ok, :empty, ""}

  defp get_storage_type(record, body_type) do
    field = body_type_field(body_type, :storage_type)

    case Map.get(record, field) do
      value when is_binary(value) -> String.to_existing_atom(value)
      value when is_atom(value) -> value
      _ -> nil
    end
  end

  # "probe" is an alias for "request" body type (used in UI components)
  defp body_type_field("request", :storage_type), do: :request_storage_type
  defp body_type_field("probe", :storage_type), do: :request_storage_type
  defp body_type_field(_, :storage_type), do: :response_storage_type
  defp body_type_field("request", :text_body), do: :request_text_body
  defp body_type_field("probe", :text_body), do: :request_text_body
  defp body_type_field(_, :text_body), do: :response_text_body
  defp body_type_field("request", :binary_body), do: :request_binary_body
  defp body_type_field("probe", :binary_body), do: :request_binary_body
  defp body_type_field(_, :binary_body), do: :response_binary_body
  defp body_type_field("request", :content_type), do: :request_content_type
  defp body_type_field("probe", :content_type), do: :request_content_type
  defp body_type_field("response", :content_type), do: :response_content_type
  defp body_type_field(_, :content_type), do: :content_type
  defp body_type_field("request", :file_path), do: :request_body_file_path
  defp body_type_field("probe", :file_path), do: :request_body_file_path
  defp body_type_field("response", :file_path), do: :response_body_file_path
  defp body_type_field(_, :file_path), do: :body_file_path

  defp handle_inline_text_body(record, tenant_id, body_type) do
    field = body_type_field(body_type, :text_body)
    text_body = Map.get(record, field)

    if is_binary(text_body) do
      mask_patterns = Settings.get_mask_body_patterns(tenant_id)
      masked_body = mask_body_with_patterns(text_body, mask_patterns)
      {:ok, :text, masked_body}
    else
      {:ok, :empty, ""}
    end
  end

  defp handle_inline_binary_body(record, body_type) do
    field = body_type_field(body_type, :binary_body)
    binary_body = Map.get(record, field)

    if is_binary(binary_body) do
      content_type = get_content_type(record, body_type)
      preview = ReactiveProxy.BodyStorage.create_preview(binary_body, content_type)
      {:ok, :binary, preview}
    else
      {:ok, :empty, ""}
    end
  end

  defp handle_file_body(record, body_type) do
    field = body_type_field(body_type, :file_path)
    body_file_path = Map.get(record, field)

    if is_binary(body_file_path) do
      retrieve_and_preview_file(body_file_path, record, body_type)
    else
      {:ok, :empty, ""}
    end
  end

  defp retrieve_and_preview_file(body_file_path, record, body_type) do
    case ReactiveProxy.BodyStorage.retrieve_body(%{
           storage_type: :file,
           file_path: body_file_path
         }) do
      {:ok, content} ->
        content_type = get_content_type(record, body_type)
        preview = ReactiveProxy.BodyStorage.create_preview(content, content_type)

        if ReactiveProxy.BodyStorage.is_binary_content?(content, content_type) do
          {:ok, :binary, preview}
        else
          {:ok, :text, preview}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_content_type(record, body_type) do
    field = body_type_field(body_type, :content_type)
    Map.get(record, field, "application/octet-stream")
  end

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
    settings = Settings.get_settings(tenant_id)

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
    cond do
      # Body file paths reach this from record columns, and on Testing.Test
      # those columns are writable over the API. Every other reader goes
      # through BodyStorage, which enforces this; keep the invariant here too
      # so wiring this up later cannot reintroduce an arbitrary file read.
      not BodyStorage.within_storage_root?(file_path) ->
        Logger.error("Refusing to search body file outside storage root: #{file_path}")
        {:error, :path_outside_storage_root}

      not text_content_type?(content_type) ->
        # Don't search binary content
        {:error, :binary_content}

      true ->
        read_file_head_for_search(file_path)
    end
  end

  defp read_file_head_for_search(file_path) do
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
  end

  # Check if content type represents text content
  defp text_content_type?(content_type) when is_binary(content_type) do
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

  defp text_content_type?(_), do: false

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
