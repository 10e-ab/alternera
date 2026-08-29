defmodule ReactiveProxy.DataRedactor do
  @moduledoc """
  Utilities for permanently redacting sensitive data from headers, query parameters,
  and request/response bodies before storage in the database.

  Unlike DataMasker which only hides data in the UI, DataRedactor permanently
  removes sensitive data before it's stored.
  """

  require Logger

  alias ReactiveProxy.Settings

  @redacted_value "[REDACTED]"

  @doc """
  Get the current redaction settings from cache.
  Returns empty lists if no settings are configured.
  Accepts an optional tenant_id for multi-tenant support.
  """
  def get_settings(tenant_id \\ nil) do
    Settings.get_settings(tenant_id)
  end

  @doc """
  Check if redaction is enabled.
  """
  def redaction_enabled?(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    settings[:redaction_enabled] || false
  end

  @doc """
  Redact headers based on current settings.
  This permanently replaces sensitive header values with [REDACTED].

  ## Examples

      iex> headers = %{"authorization" => "Bearer token123", "user-agent" => "Chrome"}
      iex> ReactiveProxy.DataRedactor.redact_headers(headers)
      %{"authorization" => "[REDACTED]", "user-agent" => "Chrome"}
  """
  def redact_headers(headers, tenant_id \\ nil)

  def redact_headers(headers, tenant_id) when is_map(headers) do
    require Logger
    # Logger.debug("DataRedactor.redact_headers called with tenant_id: #{inspect(tenant_id)}")
    # Logger.debug("Headers to redact: #{inspect(headers)}")

    if redaction_enabled?(tenant_id) do
      settings = get_settings(tenant_id)
      # Logger.debug("Redaction enabled for tenant #{inspect(tenant_id)}")
      # Logger.debug("Settings: #{inspect(settings)}")
      # Logger.debug("Headers to redact list: #{inspect(settings[:redact_headers])}")

      result = redact_map_values(headers, settings[:redact_headers] || [])
      # Logger.debug("Redacted headers result: #{inspect(result)}")
      result
    else
      # Logger.debug("Redaction not enabled for tenant #{inspect(tenant_id)}")
      headers
    end
  end

  def redact_headers(headers, _tenant_id), do: headers

  @doc """
  Redact query parameters based on current settings.
  This permanently replaces sensitive query parameter values with [REDACTED].

  ## Examples

      iex> query_params = %{"token" => "abc123", "search" => "elixir"}
      iex> ReactiveProxy.DataRedactor.redact_query_params(query_params)
      %{"token" => "[REDACTED]", "search" => "elixir"}
  """
  def redact_query_params(query_params, tenant_id \\ nil)

  def redact_query_params(query_params, tenant_id) when is_map(query_params) do
    if redaction_enabled?(tenant_id) do
      settings = get_settings(tenant_id)
      redact_map_values(query_params, settings[:redact_query_params] || [])
    else
      query_params
    end
  end

  def redact_query_params(query_params, _tenant_id), do: query_params

  @doc """
  Redact data in request/response bodies based on regex patterns.
  This permanently replaces sensitive data with [REDACTED].

  ## Examples

      iex> body = "grant_type=client_credentials&client_secret=abc123&scope=read"
      iex> ReactiveProxy.DataRedactor.redact_body(body)
      "grant_type=client_credentials&client_secret=[REDACTED]&scope=read"
  """
  def redact_body(body, tenant_id \\ nil)

  def redact_body(body, tenant_id) when is_binary(body) do
    if redaction_enabled?(tenant_id) do
      settings = get_settings(tenant_id)
      redact_body_with_patterns(body, settings[:redact_body_patterns] || [])
    else
      body
    end
  end

  def redact_body(body, _tenant_id), do: body

  @doc """
  The marker a redacted value is replaced with.

  Public so consumers can recognise an already-redacted value rather than
  hardcoding the string. Mirrors `ReactiveProxy.DataMasker.mask_value/0`.
  """
  @spec redacted_value() :: String.t()
  def redacted_value, do: @redacted_value

  @doc """
  Whether `value` is the redaction marker rather than real data.

  Redaction runs once, before storage, so anything derived from a recorded
  exchange can inherit the marker. A consumer building something that would
  SERVE the value — a mock's response headers — must recognise it and drop the
  header at creation: `Set-Cookie: [REDACTED]` is not a cookie, it is a
  placeholder that would be handed to a client.

  A LIST value counts as redacted when every element is the marker. Repeated
  `set-cookie` response headers are folded into a list by the recorder
  (`Streaming.Recording.headers_to_map/1`), and `redact_map_values/2` maps every
  element of a redacted list to the marker — so a response setting two cookies
  under a redacting tenant stores `["[REDACTED]", "[REDACTED]"]`. Matching only
  a one-element list let exactly that case through, on the header this whole
  rule exists for. An empty list is not redacted: it carries no value at all.

  ## Examples

      iex> ReactiveProxy.DataRedactor.redacted?("[REDACTED]")
      true
      iex> ReactiveProxy.DataRedactor.redacted?("session=abc123")
      false
      iex> ReactiveProxy.DataRedactor.redacted?(["[REDACTED]", "[REDACTED]"])
      true
      iex> ReactiveProxy.DataRedactor.redacted?(["[REDACTED]", "session=abc123"])
      false
      iex> ReactiveProxy.DataRedactor.redacted?([])
      false
  """
  @spec redacted?(term()) :: boolean()
  def redacted?(value) when is_binary(value), do: value == @redacted_value
  def redacted?([_ | _] = values), do: Enum.all?(values, &redacted?/1)
  def redacted?(_), do: false

  @doc """
  Redact headers with specific list of header names.
  Useful for testing or custom redaction logic.
  """
  def redact_headers_with_list(headers, redact_keys)
      when is_map(headers) and is_list(redact_keys) do
    redact_map_values(headers, redact_keys)
  end

  def redact_headers_with_list(headers, _), do: headers

  @doc """
  Redact query parameters with specific list of parameter names.
  Useful for testing or custom redaction logic.
  """
  def redact_query_params_with_list(query_params, redact_keys)
      when is_map(query_params) and is_list(redact_keys) do
    redact_map_values(query_params, redact_keys)
  end

  def redact_query_params_with_list(query_params, _), do: query_params

  @doc """
  Redact body with specific list of regex patterns.
  Useful for testing or custom redaction logic.
  """
  def redact_body_with_patterns(body, patterns) when is_binary(body) and is_list(patterns) do
    Enum.reduce(patterns, body, fn pattern, acc_body ->
      apply_regex_redaction(acc_body, pattern)
    end)
  end

  def redact_body_with_patterns(body, _patterns), do: body

  # Private helper functions

  defp redact_map_values(data_map, redact_keys) when is_map(data_map) and is_list(redact_keys) do
    require Logger
    # Normalize redact keys to lowercase for case-insensitive comparison
    normalized_redact_keys = Enum.map(redact_keys, &String.downcase/1)
    # Logger.debug("Normalized redact keys: #{inspect(normalized_redact_keys)}")

    Enum.reduce(data_map, %{}, fn {key, value}, acc ->
      key_str = to_string(key)
      normalized_key = String.downcase(key_str)

      # Logger.debug(
      #   "Checking key '#{key_str}' (normalized: '#{normalized_key}') against redact list"
      # )

      redacted_value =
        if normalized_key in normalized_redact_keys do
          # Logger.debug("Key '#{key_str}' MATCHES redact list - will redact value")
          # For list values (like Set-Cookie headers), redact each value
          case value do
            values when is_list(values) ->
              Enum.map(values, fn _ -> @redacted_value end)

            _ ->
              @redacted_value
          end
        else
          # Logger.debug("Key '#{key_str}' does not match redact list - keeping original value")
          value
        end

      Map.put(acc, key, redacted_value)
    end)
  end

  defp redact_map_values(data_map, _redact_keys), do: data_map

  defp apply_regex_redaction(body, pattern) when is_binary(body) and is_binary(pattern) do
    case compile_regex_pattern(pattern) do
      {:ok, regex} ->
        Regex.replace(regex, body, fn match ->
          # Try to preserve the structure by only replacing the value part
          cond do
            # Handle key=value format (URL encoded)
            String.contains?(match, "=") ->
              [key, _value] = String.split(match, "=", parts: 2)
              "#{key}=#{@redacted_value}"

            # Handle JSON format "key": "value"
            String.contains?(match, ":") ->
              case String.split(match, ":", parts: 2) do
                [key, _value] -> "#{String.trim(key)}: \"#{@redacted_value}\""
                _ -> @redacted_value
              end

            # Default case - replace entire match
            true ->
              @redacted_value
          end
        end)

      {:error, reason} ->
        # SECURITY: a bad redaction pattern means the body is stored UNREDACTED.
        # Never let this fail silently — surface it so operators can fix the pattern.
        Logger.warning(
          "[DataRedactor] Redaction regex failed to compile; body stored UNREDACTED. " <>
            "pattern=#{inspect(pattern)}, reason=#{inspect(reason)}"
        )

        body
    end
  end

  defp apply_regex_redaction(body, _pattern), do: body

  defp compile_regex_pattern(pattern) when is_binary(pattern) do
    Regex.compile(pattern)
  end
end
