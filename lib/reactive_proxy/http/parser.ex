defmodule ReactiveProxy.HTTP.Parser do
  @moduledoc """
  Robust HTTP/1.1 parser inspired by mitmproxy's approach.
  Implements a state machine to handle HTTP parsing reliably.
  """

  require Logger

  defstruct [
    # :request_line, :headers, :body, :complete
    :state,
    # Accumulated data buffer
    :buffer,
    # HTTP method
    :method,
    # Request URI
    :uri,
    # HTTP version
    :version,
    # Accumulated headers
    :headers,
    # Request body
    :body,
    # Expected content length
    :content_length,
    # Current body size
    :body_size,
    # Transfer encoding (chunked, etc)
    :transfer_encoding
  ]

  @max_line_length 8192
  @max_header_length 32768

  @doc """
  Create a new parser instance
  """
  def new do
    %__MODULE__{
      state: :request_line,
      buffer: "",
      headers: %{},
      body: "",
      body_size: 0
    }
  end

  @doc """
  Parse incoming data through the state machine
  """
  def parse(%__MODULE__{state: :complete} = parser, _data) do
    {:complete, parser}
  end

  def parse(%__MODULE__{} = parser, data) when is_binary(data) do
    updated_parser = %{parser | buffer: (parser.buffer || "") <> data}

    case updated_parser.state do
      :request_line -> parse_request_line(updated_parser)
      :headers -> parse_headers(updated_parser)
      :body -> parse_body(updated_parser)
      :complete -> {:complete, updated_parser}
    end
  end

  # Parse the HTTP request line
  defp parse_request_line(%__MODULE__{buffer: buffer} = parser) do
    case find_line_end(buffer) do
      {:ok, line, rest} ->
        if byte_size(line) > @max_line_length do
          {:error, :request_line_too_long}
        else
          case parse_http_request_line(line) do
            {:ok, method, uri, version} ->
              parser = %{
                parser
                | state: :headers,
                  buffer: rest,
                  method: method,
                  uri: uri,
                  version: version
              }

              # Continue parsing
              parse_headers(parser)

            {:error, reason} ->
              {:error, {:invalid_request_line, reason}}
          end
        end

      :need_more_data ->
        if byte_size(buffer) > @max_line_length do
          {:error, :request_line_too_long}
        else
          {:need_more_data, parser}
        end
    end
  end

  # Parse HTTP headers
  defp parse_headers(%__MODULE__{buffer: buffer, headers: headers} = parser) do
    case find_line_end(buffer) do
      {:ok, "", rest} ->
        # Empty line means headers are complete
        parser = %{parser | state: :body, buffer: rest}

        # Determine expected body size
        parser = determine_body_size(parser)

        # Continue to body parsing
        parse_body(parser)

      {:ok, line, rest} ->
        # Parse header line
        case parse_header_line(line, headers) do
          {:ok, updated_headers} ->
            parser = %{parser | buffer: rest, headers: updated_headers}
            # Continue parsing headers
            parse_headers(parser)

          {:error, reason} ->
            {:error, {:invalid_header, reason}}
        end

      :need_more_data ->
        if byte_size(buffer) > @max_header_length do
          {:error, :headers_too_large}
        else
          {:need_more_data, parser}
        end
    end
  end

  # Parse request body
  defp parse_body(%__MODULE__{content_length: nil} = parser) do
    # No body expected
    {:complete, %{parser | state: :complete}}
  end

  defp parse_body(%__MODULE__{content_length: 0} = parser) do
    # No body expected
    {:complete, %{parser | state: :complete}}
  end

  defp parse_body(%__MODULE__{transfer_encoding: "chunked"} = parser) do
    # Handle chunked encoding
    parse_chunked_body(parser)
  end

  defp parse_body(%__MODULE__{buffer: buffer, body: body, content_length: expected} = parser)
       when is_integer(expected) do
    current_size = byte_size(body) + byte_size(buffer)

    cond do
      current_size >= expected ->
        # We have enough data
        needed = expected - byte_size(body)
        <<body_part::binary-size(needed), rest::binary>> = buffer

        parser = %{
          parser
          | state: :complete,
            body: body <> body_part,
            buffer: rest,
            body_size: expected
        }

        {:complete, parser}

      current_size < expected ->
        # Need more data
        parser = %{parser | body: body <> buffer, buffer: "", body_size: current_size}
        {:need_more_data, parser}
    end
  end

  # Parse HTTP request line (METHOD URI VERSION)
  defp parse_http_request_line(line) do
    case String.split(line, " ", parts: 3) do
      [method, uri, version] ->
        if valid_http_version?(version) do
          {:ok, method, parse_uri(uri), parse_version(version)}
        else
          {:error, {:invalid_version, version}}
        end

      _ ->
        {:error, :malformed_request_line}
    end
  end

  # Parse a header line
  defp parse_header_line(line, headers) do
    case String.split(line, ":", parts: 2) do
      [name, value] ->
        name = String.trim(name)
        value = String.trim(value)

        if valid_header_name?(name) do
          # Store header (handle multiple values)
          updated =
            Map.update(headers, name, value, fn existing ->
              existing <> ", " <> value
            end)

          {:ok, updated}
        else
          {:error, {:invalid_header_name, name}}
        end

      _ ->
        {:error, :malformed_header}
    end
  end

  # Find line ending in buffer
  defp find_line_end(buffer) do
    case :binary.match(buffer, "\r\n") do
      {pos, 2} ->
        <<line::binary-size(pos), "\r\n", rest::binary>> = buffer
        {:ok, line, rest}

      :nomatch ->
        :need_more_data
    end
  end

  # Validate HTTP version
  defp valid_http_version?(version) do
    Regex.match?(~r/^HTTP\/\d+\.\d+$/i, version)
  end

  # Validate header name
  defp valid_header_name?(name) do
    # Header names should be tokens (no spaces, special chars)
    Regex.match?(~r/^[!#$%&'*+\-.0-9A-Z^_`a-z|~]+$/, name)
  end

  # Parse URI
  defp parse_uri("*"), do: {:asterisk}

  defp parse_uri(uri) when is_binary(uri) do
    cond do
      String.starts_with?(uri, "http://") or String.starts_with?(uri, "https://") ->
        {:absolute_uri, uri}

      String.starts_with?(uri, "/") ->
        {:abs_path, uri}

      true ->
        # For CONNECT method
        {:authority, uri}
    end
  end

  # Parse HTTP version
  defp parse_version("HTTP/1.0"), do: {1, 0}
  defp parse_version("HTTP/1.1"), do: {1, 1}
  defp parse_version("HTTP/2.0"), do: {2, 0}
  # Default
  defp parse_version(_), do: {1, 1}

  # Determine expected body size based on headers and method
  defp determine_body_size(%__MODULE__{method: method, headers: headers} = parser) do
    cond do
      # No body for certain methods
      method in ["GET", "HEAD", "DELETE", "CONNECT"] ->
        %{parser | content_length: nil}

      # Check for Transfer-Encoding
      Map.has_key?(headers, "Transfer-Encoding") ->
        encoding = String.downcase(headers["Transfer-Encoding"])

        if String.contains?(encoding, "chunked") do
          %{parser | transfer_encoding: "chunked"}
        else
          %{parser | content_length: nil}
        end

      # Check for Content-Length
      Map.has_key?(headers, "Content-Length") ->
        case Integer.parse(headers["Content-Length"]) do
          {length, _} when length >= 0 ->
            %{parser | content_length: length}

          _ ->
            %{parser | content_length: nil}
        end

      # No body indicators
      true ->
        %{parser | content_length: nil}
    end
  end

  # Parse chunked body (simplified)
  defp parse_chunked_body(%__MODULE__{buffer: buffer, body: body} = parser) do
    # This is a simplified implementation
    # Full implementation would parse chunk sizes
    case find_chunk_end(buffer) do
      {:ok, chunk, rest} ->
        if chunk == "0" do
          # Last chunk
          {:complete, %{parser | state: :complete, body: body, buffer: rest}}
        else
          parser = %{parser | body: body <> chunk, buffer: rest}
          parse_chunked_body(parser)
        end

      :need_more_data ->
        {:need_more_data, parser}
    end
  end

  defp find_chunk_end(buffer) do
    # Simplified - real implementation would parse chunk size
    case :binary.match(buffer, "0\r\n\r\n") do
      {pos, _} ->
        <<data::binary-size(pos), _rest::binary>> = buffer
        {:ok, data, ""}

      :nomatch ->
        :need_more_data
    end
  end

  @doc """
  Convert parser result to request_data map for compatibility
  """
  def to_request_data(%__MODULE__{} = parser) do
    %{
      method: parser.method,
      uri: parser.uri,
      version: parser.version,
      headers: parser.headers,
      body: parser.body
    }
  end
end
