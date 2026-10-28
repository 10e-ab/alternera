defmodule AlterneraProxyWeb.XmlFormatter do
  @moduledoc """
  Web utility module for XML formatting operations.
  Provides pure functions for prettifying XML content.

  Formats xmerl's record tree. The content is traffic, so it is parsed
  through `AlterneraProxy.SafeXml`: a document with a `DOCTYPE`, or one that
  would create too many atoms, is not XML as far as this module goes and is
  shown as it was recorded.
  """

  alias AlterneraProxy.SafeXml

  @doc """
  Prettifies XML content with proper indentation.
  Returns {:ok, prettified_xml} or :error

  The document's own XML declaration is kept as it is written, on the
  first line, and none is added when the document has none: a pipeline
  step that adds or drops the declaration shows as a change.

  ## Examples

      iex> XmlFormatter.prettify_xml("<root><item>value</item></root>")
      {:ok, "<root>\\n  <item>value</item>\\n</root>"}

      iex> XmlFormatter.prettify_xml(~s(<?xml version="1.0" encoding="UTF-8"?><root/>))
      {:ok, ~s(<?xml version="1.0" encoding="UTF-8"?>\\n<root/>)}

      iex> XmlFormatter.prettify_xml("not xml")
      :error
  """
  def prettify_xml(content) when is_binary(content) do
    case SafeXml.scan(content) do
      {:ok, xml_element} ->
        # Export with pretty printing using xmerl's formatting
        # Note: :xmerl_xml doesn't support direct indentation,
        # so we'll manually format the output
        formatted = format_xml_element(xml_element, 0)
        {:ok, declaration(content) <> formatted}

      {:error, _reason} ->
        :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def prettify_xml(_), do: :error

  # The declaration the document starts with, as written, and a line break;
  # "" without one.
  defp declaration(content) do
    case Regex.run(~r/\A\s*(<\?xml\s[^?]*\?>)/, content) do
      [_, declaration] -> declaration <> "\n"
      nil -> ""
    end
  end

  @doc """
  Detects if content is likely XML based on content type or structure.

  ## Examples

      iex> XmlFormatter.xml_content?("application/xml", "<root></root>")
      true

      iex> XmlFormatter.xml_content?("text/plain", "plain text")
      false
  """
  def xml_content?(content_type, content)
      when is_binary(content_type) and is_binary(content) do
    cond do
      # Check content type
      String.contains?(String.downcase(content_type), ["xml", "soap"]) ->
        true

      # Check if content starts with XML declaration or tag
      String.match?(String.trim(content), ~r/^<\?xml|^<[a-zA-Z]/) ->
        # Try to validate it's actually parseable XML
        validate_xml_structure(content)

      true ->
        false
    end
  end

  def xml_content?(_, _), do: false

  # Private functions

  defp validate_xml_structure(content), do: match?({:ok, _}, SafeXml.scan(content))

  # Format an XML element with indentation
  defp format_xml_element(element, indent_level) do
    indent = String.duplicate("  ", indent_level)

    case element do
      # Handle xmlElement records from xmerl
      {:xmlElement, name, _expanded, _nsinfo, _namespace, _parents, _pos, attributes, content,
       _language, _xmlbase, _elementdef} ->
        # Convert tag name
        tag = to_string(name)

        # Format attributes
        attrs =
          case attributes do
            [] ->
              ""

            attrs_list ->
              formatted_attrs =
                Enum.map(attrs_list, fn
                  {:xmlAttribute, attr_name, _expanded, _nsinfo, _namespace, _parents, _pos,
                   _lang, attr_value, _normalized} ->
                    " #{to_string(attr_name)}=\"#{escape_xml(to_string(attr_value))}\""
                end)

              Enum.join(formatted_attrs, "")
          end

        # Format content
        case content do
          [] ->
            # Self-closing tag
            "#{indent}<#{tag}#{attrs}/>\n"

          content_list ->
            # Check if content is only text (no child elements)
            has_elements? =
              Enum.any?(content_list, fn
                {:xmlElement, _, _, _, _, _, _, _, _, _, _, _} -> true
                _ -> false
              end)

            if has_elements? do
              # Has child elements - format with newlines
              formatted_children =
                Enum.map_join(content_list, "", fn child ->
                  format_xml_element(child, indent_level + 1)
                end)

              "#{indent}<#{tag}#{attrs}>\n#{formatted_children}#{indent}</#{tag}>\n"
            else
              # Only text content - keep inline
              text =
                content_list
                |> Enum.map_join("", fn
                  {:xmlText, _parents, _pos, _lang, text_value, _type} ->
                    String.trim(to_string(text_value))

                  _ ->
                    ""
                end)
                |> escape_xml()

              "#{indent}<#{tag}#{attrs}>#{text}</#{tag}>\n"
            end
        end

      # Handle text nodes
      {:xmlText, _parents, _pos, _lang, text_value, _type} ->
        text = String.trim(to_string(text_value))

        if text == "" do
          ""
        else
          "#{indent}#{escape_xml(text)}\n"
        end

      # Ignore other node types (comments, PI, etc.)
      _ ->
        ""
    end
  end

  # Escape special XML characters
  defp escape_xml(str) do
    str
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
