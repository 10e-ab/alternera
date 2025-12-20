defmodule ReactiveProxyWeb.JsonFormatter do
  @moduledoc """
  Web utility module for JSON formatting operations.
  Provides pure functions for prettifying and handling nested JSON.

  This module contains NO presentation logic - all formatting is done
  client-side via JavaScript for better security and performance.
  """

  @doc """
  Prettifies JSON content with proper indentation.
  Returns {:ok, prettified_json} or :error

  ## Examples

      iex> JsonFormatter.prettify_json(~s({"key":"value"}))
      {:ok, ~s({\n  "key": "value"\n})}

      iex> JsonFormatter.prettify_json("not json")
      :error
  """
  def prettify_json(content) when is_binary(content) do
    try do
      case Jason.decode(content) do
        {:ok, json} ->
          case Jason.encode(json, pretty: true) do
            {:ok, prettified} -> {:ok, prettified}
            {:error, _} -> :error
          end

        {:error, _} ->
          :error
      end
    rescue
      _ -> :error
    end
  end

  def prettify_json(_), do: :error

  @doc """
  Detects if content is likely JSON based on content type or structure.

  ## Examples

      iex> JsonFormatter.is_json_content?("application/json", ~s({"key":"value"}))
      true

      iex> JsonFormatter.is_json_content?("text/plain", "plain text")
      false

      iex> JsonFormatter.is_json_content?(nil, ~s({"key":"value"}))
      true
  """
  def is_json_content?(content_type, content)
      when is_binary(content_type) and is_binary(content) do
    is_json_type = String.contains?(String.downcase(content_type), "json")

    if is_json_type do
      true
    else
      # Fall back to content detection if content type doesn't indicate JSON
      case String.trim(content) do
        "{" <> _ -> true
        "[" <> _ -> true
        _ -> false
      end
    end
  end

  def is_json_content?(_, content) when is_binary(content) do
    # No content type, try to detect JSON from content
    case String.trim(content) do
      "{" <> _ -> true
      "[" <> _ -> true
      _ -> false
    end
  end

  def is_json_content?(_, _), do: false

  @doc """
  Prettifies JSON and optionally expands nested JSON strings.
  Returns {:ok, prettified_json} or :error

  When expand_nested is true, any JSON strings found as values will be
  parsed and expanded inline rather than displayed as escaped strings.

  ## Examples

      iex> content = ~s({"data": "{\\"nested\\": true}"})
      iex> JsonFormatter.prettify_json_with_nested(content, false)
      {:ok, ~s({\n  "data": "{\\"nested\\": true}"\n})}

      iex> JsonFormatter.prettify_json_with_nested(content, true)
      {:ok, ~s({\n  "data": {\n    "nested": true\n  }\n})}
  """
  def prettify_json_with_nested(content, expand_nested \\ false)

  def prettify_json_with_nested(content, expand_nested) when is_binary(content) do
    try do
      case Jason.decode(content) do
        {:ok, json} ->
          # Optionally expand nested JSON strings
          processed_json = if expand_nested, do: expand_nested_json(json), else: json

          case Jason.encode(processed_json, pretty: true) do
            {:ok, prettified} ->
              {:ok, prettified}

            {:error, _} ->
              :error
          end

        {:error, _} ->
          :error
      end
    rescue
      _ -> :error
    end
  end

  def prettify_json_with_nested(_, _), do: :error

  @doc """
  Detects if JSON data contains nested JSON strings.

  Recursively checks all string values in the data structure to see
  if any contain valid JSON that could be expanded.

  ## Examples

      iex> JsonFormatter.has_nested_json?(%{"data" => "{\\"nested\\": true}"})
      true

      iex> JsonFormatter.has_nested_json?(%{"data" => "plain string"})
      false
  """
  def has_nested_json?(data) when is_map(data) do
    Enum.any?(data, fn
      {_key, value} when is_binary(value) ->
        detect_nested_json(value)

      {_key, value} ->
        has_nested_json?(value)
    end)
  end

  def has_nested_json?(data) when is_list(data) do
    Enum.any?(data, &has_nested_json?/1)
  end

  def has_nested_json?(_), do: false

  @doc """
  Detects if a string contains valid nested JSON.

  Returns true if the string starts with { or [ and can be successfully
  parsed as JSON.

  ## Examples

      iex> JsonFormatter.detect_nested_json("{\\"key\\": \\"value\\"}")
      true

      iex> JsonFormatter.detect_nested_json("plain string")
      false
  """
  def detect_nested_json(str) when is_binary(str) do
    trimmed = String.trim(str)

    if String.starts_with?(trimmed, ["{", "["]) do
      case Jason.decode(str) do
        {:ok, _} -> true
        {:error, _} -> false
      end
    else
      false
    end
  end

  def detect_nested_json(_), do: false

  # Private functions

  @doc false
  defp expand_nested_json(data) when is_map(data) do
    Map.new(data, fn
      {key, value} when is_binary(value) ->
        if detect_nested_json(value) do
          case Jason.decode(value) do
            {:ok, nested} -> {key, expand_nested_json(nested)}
            {:error, _} -> {key, value}
          end
        else
          {key, value}
        end

      {key, value} when is_map(value) or is_list(value) ->
        {key, expand_nested_json(value)}

      {key, value} ->
        {key, value}
    end)
  end

  defp expand_nested_json(data) when is_list(data) do
    Enum.map(data, fn
      value when is_binary(value) ->
        if detect_nested_json(value) do
          case Jason.decode(value) do
            {:ok, nested} -> expand_nested_json(nested)
            {:error, _} -> value
          end
        else
          value
        end

      value when is_map(value) or is_list(value) ->
        expand_nested_json(value)

      value ->
        value
    end)
  end

  defp expand_nested_json(data), do: data
end
