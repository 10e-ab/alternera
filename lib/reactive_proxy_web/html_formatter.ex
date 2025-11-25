defmodule ReactiveProxyWeb.HtmlFormatter do
  @moduledoc """
  Web utility module for HTML formatting operations.
  Provides pure functions for prettifying HTML content.

  Uses a custom parser for HTML formatting with proper indentation.
  """

  @doc """
  Prettifies HTML content with proper indentation.
  Returns {:ok, prettified_html} or :error

  ## Examples

      iex> HtmlFormatter.prettify_html("<div><p>Hello</p></div>")
      {:ok, "<div>\\n  <p>Hello</p>\\n</div>"}

      iex> HtmlFormatter.prettify_html("not html")
      :error
  """
  def prettify_html(content) when is_binary(content) do
    try do
      # Basic validation - check if it looks like HTML
      trimmed = String.trim(content)

      if String.starts_with?(trimmed, "<") and String.contains?(trimmed, ">") do
        prettified = format_html(content)
        {:ok, prettified}
      else
        :error
      end
    rescue
      _ -> :error
    catch
      :exit, _ -> :error
    end
  end

  def prettify_html(_), do: :error

  @doc """
  Detects if content is likely HTML based on content type or structure.

  ## Examples

      iex> HtmlFormatter.is_html_content?("text/html", "<html></html>")
      true

      iex> HtmlFormatter.is_html_content?("text/plain", "plain text")
      false
  """
  def is_html_content?(content_type, content)
      when is_binary(content_type) and is_binary(content) do
    cond do
      # Check content type
      String.contains?(String.downcase(content_type), "html") ->
        true

      # Check if content starts with common HTML patterns
      String.match?(String.trim(content), ~r/^<!DOCTYPE html|^<html|^<\!--/i) ->
        true

      true ->
        false
    end
  end

  def is_html_content?(_, _), do: false

  # Private functions

  # Simple HTML formatter with indentation
  defp format_html(html) do
    html
    |> String.trim()
    |> tokenize_html()
    |> format_tokens(0)
    |> Enum.join("")
  end

  # Tokenize HTML into tags and text
  defp tokenize_html(html) do
    parse_html(html, [], "")
  end

  defp parse_html("", tokens, current) do
    if current != "" do
      Enum.reverse([{:text, current} | tokens])
    else
      Enum.reverse(tokens)
    end
  end

  defp parse_html(<<"<!--", rest::binary>>, tokens, current) do
    # Handle comments
    case find_comment_end(rest) do
      {comment, remaining} ->
        new_tokens =
          if current != "" do
            [{:comment, "<!--" <> comment}, {:text, current} | tokens]
          else
            [{:comment, "<!--" <> comment} | tokens]
          end

        parse_html(remaining, new_tokens, "")

      nil ->
        # Malformed comment, treat as text
        parse_html(rest, tokens, current <> "<!--")
    end
  end

  defp parse_html(<<"<", rest::binary>>, tokens, current) do
    # Handle tags
    case find_tag_end(rest) do
      {tag_content, remaining} ->
        new_tokens =
          if current != "" and String.trim(current) != "" do
            [{:tag, "<" <> tag_content <> ">"}, {:text, current} | tokens]
          else
            [{:tag, "<" <> tag_content <> ">"} | tokens]
          end

        parse_html(remaining, new_tokens, "")

      nil ->
        parse_html(rest, tokens, current <> "<")
    end
  end

  defp parse_html(<<char::utf8, rest::binary>>, tokens, current) do
    parse_html(rest, tokens, current <> <<char::utf8>>)
  end

  defp find_comment_end(html) do
    case String.split(html, "-->", parts: 2) do
      [comment, rest] -> {comment <> "-->", rest}
      [_] -> nil
    end
  end

  defp find_tag_end(html) do
    find_tag_end(html, "", false, nil)
  end

  defp find_tag_end("", _acc, _in_quote, _quote_char), do: nil

  defp find_tag_end(<<char::utf8, rest::binary>>, acc, in_quote, quote_char) do
    cond do
      # Handle quotes
      char in [?", ?'] and not in_quote ->
        find_tag_end(rest, acc <> <<char::utf8>>, true, char)

      char == quote_char and in_quote ->
        find_tag_end(rest, acc <> <<char::utf8>>, false, nil)

      # Found end of tag
      char == ?> and not in_quote ->
        {acc, rest}

      true ->
        find_tag_end(rest, acc <> <<char::utf8>>, in_quote, quote_char)
    end
  end

  # Format tokens with proper indentation
  defp format_tokens(tokens, indent_level) do
    format_tokens(tokens, indent_level, [])
  end

  defp format_tokens([], _indent_level, acc), do: Enum.reverse(acc)

  defp format_tokens([{:comment, comment} | rest], indent_level, acc) do
    indent = String.duplicate("  ", indent_level)
    format_tokens(rest, indent_level, ["\n#{indent}#{comment}" | acc])
  end

  defp format_tokens([{:tag, tag} | rest], indent_level, acc) do
    cond do
      # Self-closing tag or void element
      is_self_closing?(tag) or is_void_element?(tag) ->
        indent = String.duplicate("  ", indent_level)
        format_tokens(rest, indent_level, ["\n#{indent}#{tag}" | acc])

      # Closing tag
      is_closing_tag?(tag) ->
        indent = String.duplicate("  ", indent_level - 1)
        format_tokens(rest, indent_level - 1, ["\n#{indent}#{tag}" | acc])

      # Opening tag
      true ->
        indent = String.duplicate("  ", indent_level)
        format_tokens(rest, indent_level + 1, ["\n#{indent}#{tag}" | acc])
    end
  end

  defp format_tokens([{:text, text} | rest], indent_level, acc) do
    trimmed = String.trim(text)

    if trimmed == "" do
      format_tokens(rest, indent_level, acc)
    else
      # Check if next token is a closing tag - if so, keep inline
      case rest do
        [{:tag, tag} | _] when byte_size(tag) < 100 ->
          if is_closing_tag?(tag) do
            format_tokens(rest, indent_level, [trimmed | acc])
          else
            indent = String.duplicate("  ", indent_level)
            format_tokens(rest, indent_level, ["\n#{indent}#{trimmed}" | acc])
          end

        _ ->
          indent = String.duplicate("  ", indent_level)
          format_tokens(rest, indent_level, ["\n#{indent}#{trimmed}" | acc])
      end
    end
  end

  defp is_closing_tag?(tag) do
    String.starts_with?(tag, "</")
  end

  defp is_self_closing?(tag) do
    String.ends_with?(tag, "/>")
  end

  # HTML void elements that don't have closing tags
  defp is_void_element?(tag) do
    tag_name =
      tag
      |> String.trim_leading("<")
      |> String.split([" ", ">", "/"], parts: 2)
      |> List.first()
      |> String.downcase()

    tag_name in ~w(area base br col embed hr img input link meta param source track wbr)
  end
end
