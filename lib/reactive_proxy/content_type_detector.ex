defmodule ReactiveProxy.ContentTypeDetector do
  @moduledoc """
  Utilities for detecting and categorizing content types.
  """

  @doc """
  Detects content type from headers and content.
  Returns a best-guess content type string.
  """
  @spec detect_content_type(map(), binary()) :: String.t()
  def detect_content_type(headers, content) when is_map(headers) and is_binary(content) do
    # First, check the Content-Type header
    case get_content_type_from_headers(headers) do
      content_type when is_binary(content_type) and content_type != "" ->
        normalize_content_type(content_type)

      _ ->
        # Fall back to content inspection
        detect_from_content(content)
    end
  end

  def detect_content_type(headers, _content) when is_map(headers) do
    case get_content_type_from_headers(headers) do
      content_type when is_binary(content_type) and content_type != "" ->
        normalize_content_type(content_type)

      _ ->
        "application/octet-stream"
    end
  end

  def detect_content_type(_headers, content) when is_binary(content) do
    detect_from_content(content)
  end

  def detect_content_type(_headers, _content) do
    "application/octet-stream"
  end

  @doc """
  Checks if a content type represents binary content.
  """
  @spec is_binary_type?(String.t()) :: boolean()
  def is_binary_type?(content_type) when is_binary(content_type) do
    content_type = String.downcase(content_type)

    # Check for known text types first (to handle application/x-www-form-urlencoded)
    if is_text_type?(content_type) do
      false
    else
      Enum.any?(
        [
          "application/octet-stream",
          "image/",
          "video/",
          "audio/",
          "application/pdf",
          "application/zip",
          "application/gzip",
          "application/x-",
          "multipart/form-data",
          "application/vnd.",
          "font/"
        ],
        &String.contains?(content_type, &1)
      )
    end
  end

  def is_binary_type?(_), do: false

  @doc """
  Checks if a content type represents text content.
  """
  @spec is_text_type?(String.t()) :: boolean()
  def is_text_type?(content_type) when is_binary(content_type) do
    content_type = String.downcase(content_type)

    Enum.any?(
      [
        "text/",
        "application/json",
        "application/xml",
        "application/javascript",
        "application/x-www-form-urlencoded",
        "application/soap+xml",
        "application/rss+xml",
        "application/atom+xml"
      ],
      &String.contains?(content_type, &1)
    )
  end

  def is_text_type?(_), do: false

  @doc """
  Gets the main content type without parameters (e.g., "application/json" from "application/json; charset=utf-8").
  """
  @spec get_main_type(String.t()) :: String.t()
  def get_main_type(content_type) when is_binary(content_type) do
    content_type
    |> String.split(";")
    |> List.first()
    |> String.trim()
    |> String.downcase()
  end

  def get_main_type(_), do: "application/octet-stream"

  @doc """
  Checks if content has characteristics of binary data.
  """
  @spec has_binary_characteristics?(binary()) :: boolean()
  def has_binary_characteristics?(content) when is_binary(content) do
    # Check first 8KB for null bytes and non-printable characters
    check_size = min(byte_size(content), 8192)
    check_content = binary_part(content, 0, check_size)

    # Check for null bytes (strong indicator of binary)
    if String.contains?(check_content, <<0>>) do
      true
    else
      # Check percentage of non-printable characters
      non_printable_ratio = calculate_non_printable_ratio(check_content)
      # More than 5% non-printable = likely binary
      non_printable_ratio > 0.05
    end
  end

  def has_binary_characteristics?(_), do: false

  # Private functions

  defp get_content_type_from_headers(headers) when is_map(headers) do
    # Try different case variations of the Content-Type header
    Enum.find_value(
      [
        "content-type",
        "Content-Type",
        "CONTENT-TYPE",
        "Content-type"
      ],
      fn header_name ->
        case Map.get(headers, header_name) do
          value when is_binary(value) and value != "" -> value
          _ -> nil
        end
      end
    )
  end

  defp get_content_type_from_headers(_), do: nil

  defp normalize_content_type(content_type) when is_binary(content_type) do
    content_type
    |> String.trim()
    |> String.downcase()
  end

  defp detect_from_content(content) when is_binary(content) and byte_size(content) > 0 do
    cond do
      # Check for common file signatures/magic numbers
      String.starts_with?(content, <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A>>) ->
        "image/png"

      String.starts_with?(content, <<0xFF, 0xD8, 0xFF>>) ->
        "image/jpeg"

      String.starts_with?(content, "GIF8") ->
        "image/gif"

      String.starts_with?(content, "%PDF") ->
        "application/pdf"

      String.starts_with?(content, "PK") ->
        "application/zip"

      String.starts_with?(content, <<0x1F, 0x8B>>) ->
        "application/gzip"

      String.starts_with?(content, "BM") ->
        "image/bmp"

      String.starts_with?(content, "RIFF") and String.contains?(content, "WEBP") ->
        "image/webp"

      # Check for text formats by content patterns
      json_like?(content) ->
        "application/json"

      xml_like?(content) ->
        "application/xml"

      form_data_like?(content) ->
        "application/x-www-form-urlencoded"

      # Check if it's printable text
      String.printable?(content) and not has_binary_characteristics?(content) ->
        "text/plain"

      # Default to binary if we can't determine
      true ->
        "application/octet-stream"
    end
  end

  defp detect_from_content(_), do: "application/octet-stream"

  defp json_like?(content) when is_binary(content) do
    trimmed = String.trim(content)

    (String.starts_with?(trimmed, "{") and String.ends_with?(trimmed, "}")) or
      (String.starts_with?(trimmed, "[") and String.ends_with?(trimmed, "]"))
  end

  defp xml_like?(content) when is_binary(content) do
    trimmed = String.trim(content)

    String.starts_with?(trimmed, "<?xml") or
      (String.starts_with?(trimmed, "<") and String.ends_with?(trimmed, ">"))
  end

  defp form_data_like?(content) when is_binary(content) do
    # Check for key=value&key2=value2 pattern
    String.contains?(content, "=") and String.contains?(content, "&")
  end

  defp calculate_non_printable_ratio(content) when is_binary(content) do
    bytes = :binary.bin_to_list(content)
    total_bytes = length(bytes)

    if total_bytes == 0 do
      0.0
    else
      non_printable_count =
        Enum.count(bytes, fn byte ->
          # Consider bytes outside of printable ASCII range as non-printable
          # Allow common whitespace characters (9, 10, 13)
          not (byte >= 32 and byte <= 126) and byte not in [9, 10, 13]
        end)

      non_printable_count / total_bytes
    end
  end
end
