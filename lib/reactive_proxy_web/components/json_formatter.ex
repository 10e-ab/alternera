defmodule ReactiveProxyWeb.Components.JsonFormatter do
  @moduledoc """
  Shared JSON formatting and colorization utilities.
  Provides functions for prettifying, colorizing, and handling nested JSON.
  """

  @doc """
  Prettifies JSON content with proper indentation.
  Returns {:ok, prettified_json} or :error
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
  Prettifies JSON with colorization.
  Returns {:ok, colorized_json} or :error
  """
  def prettify_json_colored(content) when is_binary(content) do
    case prettify_json(content) do
      {:ok, prettified} ->
        colorized = colorize_json(prettified)
        {:ok, colorized}

      :error ->
        :error
    end
  end

  def prettify_json_colored(_), do: :error

  @doc """
  Prettifies JSON and optionally expands nested JSON strings.
  Returns {:ok, prettified_json} or :error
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
              # Apply colorization with nested marking if expanded
              colorized = colorize_json(prettified, expand_nested)
              {:ok, colorized}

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
  Colorizes JSON string with HTML spans for syntax highlighting.
  Optionally marks nested JSON that was expanded.
  """
  def colorize_json(json_string, mark_nested \\ false) do
    json_string
    # Escape HTML first
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
    # Color brackets and braces first (dark gray)
    |> String.replace(~r/(\{|\}|\[|\])/, "<span class=\"json-bracket\">\\1</span>")
    # Color strings (using &quot; for escaped quotes, matching everything except unescaped quotes)
    |> String.replace(
      ~r/&quot;((?:[^&]|&(?!quot;))*)&quot;/,
      "<span class=\"json-string\">&quot;\\1&quot;</span>"
    )
    # Color property names (blue) - they are strings followed by colon
    |> String.replace(
      ~r/<span class="json-string">&quot;((?:[^&]|&(?!quot;))*)&quot;<\/span>(\s*):/,
      "<span class=\"json-key\">&quot;\\1&quot;</span>\\2:"
    )
    # Color numbers (orange) - match numbers not in quotes
    |> String.replace(
      ~r/:\s*(-?\d+\.?\d*)(?=\s*[,\}\]])/,
      ": <span class=\"json-number\">\\1</span>"
    )
    # Color array numbers (including first element)
    |> String.replace(
      ~r/(\[\s*|\,\s*)(-?\d+\.?\d*)(?=\s*[,\]])/,
      "\\1<span class=\"json-number\">\\2</span>"
    )
    # Color standalone numbers in arrays
    |> String.replace(
      ~r/(\s+)(\d+\.?\d*)(?=\s*[,\]])/,
      "\\1<span class=\"json-number\">\\2</span>"
    )
    # Color booleans (purple)
    |> String.replace(
      ~r/:\s*(true|false)(?=\s*[,\}\]])/,
      ": <span class=\"json-boolean\">\\1</span>"
    )
    # Color array booleans
    |> String.replace(
      ~r/(\[\s*|\,\s*)(true|false)(?=\s*[,\]])/,
      "\\1<span class=\"json-boolean\">\\2</span>"
    )
    # Color null (gray)
    |> String.replace(
      ~r/:\s*(null)(?=\s*[,\}\]]?)/,
      ": <span class=\"json-null\">\\1</span>"
    )
    # Color array nulls
    |> String.replace(
      ~r/(\[\s*|\,\s*)(null)(?=\s*[,\]])/,
      "\\1<span class=\"json-null\">\\2</span>"
    )
    |> then(fn colored ->
      if mark_nested do
        # Mark expanded nested JSON with special class
        String.replace(
          colored,
          ~r/<span class="json-string">&quot;(\{(?:[^&]|&(?!quot;))*\})&quot;<\/span>/,
          "<span class=\"json-expanded-nested\">\\1</span>"
        )
        |> String.replace(
          ~r/<span class="json-string">&quot;(\[(?:[^&]|&(?!quot;))*\])&quot;<\/span>/,
          "<span class=\"json-expanded-nested\">\\1</span>"
        )
      else
        colored
      end
    end)
  end

  @doc """
  Detects if JSON data contains nested JSON strings.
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
  Detects if a string contains nested JSON.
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
