defmodule AlterneraWeb.HtmlFormatter do
  @moduledoc """
  Web utility module for HTML formatting operations.
  Provides pure functions for prettifying HTML content.

  Uses a custom parser for HTML formatting with proper indentation.
  """

  @max_prettify_bytes 1_048_576

  @doc """
  Prettifies HTML content with proper indentation, up to
  #{div(@max_prettify_bytes, 1024)} KiB; a larger body is `:error`.
  Returns {:ok, prettified_html} or :error

  ## Examples

      iex> HtmlFormatter.prettify_html("<div><p>Hello</p></div>")
      {:ok, "\\n<div>\\n  <p>Hello\\n  </p>\\n</div>"}

      iex> HtmlFormatter.prettify_html("not html")
      :error
  """
  def prettify_html(content) when is_binary(content) do
    # Basic validation - check if it looks like HTML
    trimmed = String.trim(content)

    # The cap is a backstop for a view that renders a recorded body in its
    # own process; a body that is not valid UTF-8 is not prettified.
    if byte_size(content) <= @max_prettify_bytes and String.valid?(content) and
         String.starts_with?(trimmed, "<") and String.contains?(trimmed, ">") do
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

  def prettify_html(_), do: :error

  @doc """
  Detects if content is likely HTML based on content type or structure.

  ## Examples

      iex> HtmlFormatter.html_content?("text/html", "<html></html>")
      true

      iex> HtmlFormatter.html_content?("text/plain", "plain text")
      false
  """
  def html_content?(content_type, content)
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

  def html_content?(_, _), do: false

  # Private functions

  # Simple HTML formatter with indentation
  defp format_html(html) do
    html
    |> String.trim()
    |> tokenize_html()
    |> format_tokens(0)
    |> Enum.join("")
  end

  # Tokenize HTML into tags and text. Linear in the input: each delimiter
  # is found with `:binary.match/2` from where the last one ended, and a
  # tag or comment that is never closed makes the rest text instead of
  # being looked for again from the next byte (which made a body of
  # unterminated `<` cost the square of its length).
  defp tokenize_html(html) do
    parse_html(html, [], "", true)
  end

  defp parse_html("", tokens, current, _comment_end?) do
    if current != "" do
      Enum.reverse([{:text, current} | tokens])
    else
      Enum.reverse(tokens)
    end
  end

  defp parse_html(<<"<!--", rest::binary>>, tokens, current, true) do
    # Handle comments
    case find_comment_end(rest) do
      {comment, remaining} ->
        new_tokens =
          if current != "" do
            [{:comment, "<!--" <> comment}, {:text, current} | tokens]
          else
            [{:comment, "<!--" <> comment} | tokens]
          end

        parse_html(remaining, new_tokens, "", true)

      nil ->
        # Malformed comment, treat as text; no later comment can end either.
        parse_html(rest, tokens, current <> "<!--", false)
    end
  end

  defp parse_html(<<"<", rest::binary>>, tokens, current, comment_end?) do
    # Handle tags
    case find_tag_end(rest) do
      {tag_content, remaining} ->
        new_tokens =
          if current != "" and String.trim(current) != "" do
            [{:tag, "<" <> tag_content <> ">"}, {:text, current} | tokens]
          else
            [{:tag, "<" <> tag_content <> ">"} | tokens]
          end

        parse_html(remaining, new_tokens, "", comment_end?)

      nil ->
        # A tag that never ends: the rest is text.
        parse_html("", tokens, current <> "<" <> rest, comment_end?)
    end
  end

  # Text up to the next `<`.
  defp parse_html(html, tokens, current, comment_end?) do
    case :binary.match(html, "<") do
      {at, _} ->
        <<text::binary-size(^at), rest::binary>> = html
        parse_html(rest, tokens, current <> text, comment_end?)

      :nomatch ->
        parse_html("", tokens, current <> html, comment_end?)
    end
  end

  defp find_comment_end(html) do
    case :binary.split(html, "-->") do
      [comment, rest] -> {comment <> "-->", rest}
      [_] -> nil
    end
  end

  # The tag's content up to the first `>` outside quotes, and what follows
  # it; nil when there is none.
  defp find_tag_end(html), do: find_tag_end(html, 0)

  defp find_tag_end(html, from) do
    case :binary.match(html, [">", "\"", "'"], scope: {from, byte_size(html) - from}) do
      :nomatch ->
        nil

      {at, 1} ->
        case :binary.at(html, at) do
          ?> ->
            <<content::binary-size(^at), ?>, rest::binary>> = html
            {content, rest}

          quote ->
            after_quote = at + 1

            case :binary.match(html, <<quote>>,
                   scope: {after_quote, byte_size(html) - after_quote}
                 ) do
              {close, 1} -> find_tag_end(html, close + 1)
              :nomatch -> nil
            end
        end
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
      self_closing?(tag) or void_element?(tag) ->
        indent = String.duplicate("  ", indent_level)
        format_tokens(rest, indent_level, ["\n#{indent}#{tag}" | acc])

      # Closing tag
      closing_tag?(tag) ->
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
          if closing_tag?(tag) do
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

  defp closing_tag?(tag) do
    String.starts_with?(tag, "</")
  end

  defp self_closing?(tag) do
    String.ends_with?(tag, "/>")
  end

  # HTML void elements that don't have closing tags
  defp void_element?(tag) do
    tag_name =
      tag
      |> String.trim_leading("<")
      |> String.split([" ", ">", "/"], parts: 2)
      |> List.first()
      |> String.downcase()

    tag_name in ~w(area base br col embed hr img input link meta param source track wbr)
  end
end
