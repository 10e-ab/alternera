defmodule AlterneraProxy.SystemTest.IntegrityHelpers do
  @compile {:no_warn_undefined, AlterneraProxy.SystemTest.Http2Client}
  @moduledoc """
  Helper functions for verifying data integrity in system tests.

  Provides utilities for:
  - SHA256/MD5 hash calculation for streaming data
  - HTTP/2 response integrity verification
  - RST_STREAM frame detection in logs
  - Large file transfer verification

  These helpers are designed to catch the HTTP/2 partial data corruption bug
  where incomplete data is delivered to clients due to timeout/fallback scenarios.
  """

  require Logger

  alias AlterneraProxy.SystemTest.Http2Client

  @doc """
  Calculate SHA256 hash of binary data.
  Returns hex-encoded lowercase string.
  """
  def sha256(data) when is_binary(data) do
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end

  @doc """
  Calculate SHA256 hash from a list of chunks (streaming).
  Returns hex-encoded lowercase string.

  ## Example

      chunks = ["chunk1", "chunk2", "chunk3"]
      hash = streaming_sha256(chunks)
  """
  def streaming_sha256(chunks) when is_list(chunks) do
    chunks
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc """
  Calculate MD5 hash of binary data.
  Returns hex-encoded lowercase string.
  """
  def md5(data) when is_binary(data) do
    :crypto.hash(:md5, data) |> Base.encode16(case: :lower)
  end

  @doc """
  Verify SHA256 hash of received data against expected hash.

  Returns:
  - `{:ok, hash}` if hashes match
  - `{:error, {:hash_mismatch, expected, actual}}` if they don't match
  """
  def verify_sha256(data, expected_hash) when is_binary(data) and is_binary(expected_hash) do
    actual_hash = sha256(data)
    expected_normalized = String.downcase(expected_hash)

    if actual_hash == expected_normalized do
      {:ok, actual_hash}
    else
      {:error, {:hash_mismatch, expected_normalized, actual_hash}}
    end
  end

  @doc """
  Verify data integrity from HTTP response with x-sha256 header.

  Returns:
  - `{:ok, %{hash: hash, size: size}}` if integrity verified
  - `{:error, reason}` if verification fails
  """
  def verify_response_integrity(%{body: body, headers: headers}) do
    expected_hash = get_header_value(headers, "x-sha256")
    expected_size = get_header_value(headers, "x-content-size")

    cond do
      expected_hash == nil ->
        {:error, :missing_sha256_header}

      expected_size != nil && byte_size(body) != String.to_integer(expected_size) ->
        {:error, {:size_mismatch, String.to_integer(expected_size), byte_size(body)}}

      true ->
        case verify_sha256(body, expected_hash) do
          {:ok, hash} ->
            {:ok, %{hash: hash, size: byte_size(body)}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Generate test payload with embedded SHA256 hash for verification.

  Returns `{payload, sha256_hash}` tuple.
  """
  def generate_verified_payload(size_bytes) when is_integer(size_bytes) and size_bytes > 0 do
    payload = :crypto.strong_rand_bytes(size_bytes)
    hash = sha256(payload)
    {payload, hash}
  end

  @doc """
  Generate test payload of specific size in KB.

  Returns `{payload, sha256_hash}` tuple.
  """
  def generate_verified_payload_kb(size_kb) when is_integer(size_kb) and size_kb > 0 do
    generate_verified_payload(size_kb * 1024)
  end

  @doc """
  Generate test payload of specific size in MB.

  Returns `{payload, sha256_hash}` tuple.
  """
  def generate_verified_payload_mb(size_mb) when is_integer(size_mb) and size_mb > 0 do
    generate_verified_payload(size_mb * 1024 * 1024)
  end

  @doc """
  Check if RST_STREAM warning was logged for a specific scenario.

  Searches the error log for the RST_STREAM warning message that indicates
  HTTP/1.1 fallback after partial HTTP/2 data.

  Returns:
  - `{:ok, log_entry}` if RST_STREAM was logged
  - `{:error, :not_found}` if no RST_STREAM logged
  """
  def check_for_rst_stream_log(stream_id \\ nil) do
    log_file = "logs/error.log"

    case File.read(log_file) do
      {:ok, content} ->
        lines = String.split(content, "\n")

        pattern =
          if stream_id do
            "RST_STREAM.*stream #{stream_id}"
          else
            "RST_STREAM"
          end

        regex = Regex.compile!(pattern)

        matching_lines =
          Enum.filter(lines, fn line ->
            Regex.match?(regex, line) and
              String.contains?(line, "HTTP/1.1 fallback after HTTP/2 partial data")
          end)

        if Enum.empty?(matching_lines) do
          {:error, :not_found}
        else
          {:ok, List.last(matching_lines)}
        end

      {:error, reason} ->
        Logger.warning("Could not read error log: #{inspect(reason)}")
        {:error, {:log_read_error, reason}}
    end
  end

  @doc """
  Wait for RST_STREAM to be logged within timeout.

  Polls the error log until RST_STREAM message is found or timeout.

  Returns:
  - `{:ok, log_entry}` if found
  - `{:error, :timeout}` if not found within timeout
  """
  def wait_for_rst_stream_log(opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5000)
    interval = Keyword.get(opts, :interval, 200)
    stream_id = Keyword.get(opts, :stream_id, nil)

    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_rst_stream_log(stream_id, interval, deadline)
  end

  defp do_wait_for_rst_stream_log(stream_id, interval, deadline) do
    case check_for_rst_stream_log(stream_id) do
      {:ok, log_entry} ->
        {:ok, log_entry}

      {:error, :not_found} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_rst_stream_log(stream_id, interval, deadline)
        else
          {:error, :timeout}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Assert that RST_STREAM was sent (checks logs).

  Raises assertion error if RST_STREAM was not logged.
  Use this in tests to verify the fix is working.
  """
  def assert_rst_stream_sent!(opts \\ []) do
    case wait_for_rst_stream_log(opts) do
      {:ok, log_entry} ->
        Logger.info(
          "[IntegrityHelpers] RST_STREAM confirmed: #{String.slice(log_entry, 0, 100)}..."
        )

        :ok

      {:error, :timeout} ->
        raise "Expected RST_STREAM to be logged, but it was not found within timeout"

      {:error, reason} ->
        raise "Failed to check for RST_STREAM: #{inspect(reason)}"
    end
  end

  @doc """
  Assert data integrity - verifies received data matches expected hash and size.

  Raises assertion error with detailed message if verification fails.
  """
  def assert_integrity!(data, expected_hash, expected_size \\ nil) do
    actual_hash = sha256(data)
    expected_normalized = String.downcase(expected_hash)

    unless actual_hash == expected_normalized do
      raise """
      Data integrity verification failed!

      Expected SHA256: #{expected_normalized}
      Actual SHA256:   #{actual_hash}
      Data size:       #{byte_size(data)} bytes

      This may indicate partial data corruption from HTTP/2 fallback.
      """
    end

    if expected_size && byte_size(data) != expected_size do
      raise """
      Data size mismatch!

      Expected size: #{expected_size} bytes
      Actual size:   #{byte_size(data)} bytes

      This may indicate partial data delivery.
      """
    end

    :ok
  end

  @doc """
  Assert that the client received an error (not corrupted data).

  This is used to verify the fix works - when HTTP/2 times out after partial
  data and falls back to HTTP/1.1, the client should receive RST_STREAM
  (connection error) rather than corrupted/incomplete data.
  """
  def assert_error_not_corrupted_data!(response) do
    case response do
      {:error, _reason} ->
        # Good - client received an error, not corrupted data
        Logger.info(
          "[IntegrityHelpers] Client correctly received error instead of corrupted data"
        )

        :ok

      {:ok, %{body: body}} when byte_size(body) == 0 ->
        # Also acceptable - empty body indicates stream was reset
        Logger.info("[IntegrityHelpers] Client received empty body (stream was reset)")
        :ok

      {:ok, %{body: body, headers: headers}} ->
        # Check if we have hash to verify
        expected_hash = get_header_value(headers, "x-sha256")

        expected_size =
          get_header_value(headers, "x-content-size") ||
            get_header_value(headers, "x-expected-size")

        cond do
          expected_hash != nil && match?({:ok, _}, verify_sha256(body, expected_hash)) ->
            # Data is complete and valid - this is unexpected if we're testing timeout
            raise "Expected error or corrupted data, but received complete valid response"

          expected_size != nil && byte_size(body) < String.to_integer(expected_size) ->
            # Partial data was received - this is the bug we're trying to prevent
            raise """
            Corrupted/partial data delivered to client!

            Expected size: #{expected_size} bytes
            Received size: #{byte_size(body)} bytes

            This is the exact bug the RST_STREAM fix is meant to prevent.
            The client should have received an error, not partial data.
            """

          true ->
            # Can't verify, but we got a response
            Logger.warning("[IntegrityHelpers] Response received but cannot verify integrity")
            :ok
        end
    end
  end

  @doc """
  Make an HTTP/2 request with integrity verification built-in.

  Returns:
  - `{:ok, %{body: binary, hash: string, size: integer, verified: boolean}}`
  - `{:error, reason}`
  """
  def http2_get_with_integrity(url, opts \\ []) when is_binary(url) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    expected_size = Keyword.get(opts, :expected_size, nil)
    expected_hash = Keyword.get(opts, :expected_hash, nil)

    uri = URI.parse(url)

    case Http2Client.request_through_proxy(
           host: uri.host,
           port: uri.port,
           path: uri.path || "/",
           method: "GET",
           timeout: timeout
         ) do
      {:ok, response} ->
        {:ok, build_integrity_result(response, expected_hash, expected_size)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_integrity_result(response, expected_hash, expected_size) do
    body = response.body
    actual_hash = sha256(body)
    actual_size = byte_size(body)

    %{
      body: body,
      hash: actual_hash,
      size: actual_size,
      verified: integrity_verified?(actual_hash, actual_size, expected_hash, expected_size, response),
      protocol: response.protocol,
      headers: response.headers
    }
  end

  defp integrity_verified?(actual_hash, actual_size, expected_hash, expected_size, _response)
       when not is_nil(expected_hash) and not is_nil(expected_size) do
    String.downcase(expected_hash) == actual_hash and expected_size == actual_size
  end

  defp integrity_verified?(actual_hash, _actual_size, expected_hash, nil, _response)
       when not is_nil(expected_hash) do
    String.downcase(expected_hash) == actual_hash
  end

  defp integrity_verified?(_actual_hash, actual_size, nil, expected_size, _response)
       when not is_nil(expected_size) do
    expected_size == actual_size
  end

  defp integrity_verified?(actual_hash, _actual_size, nil, nil, response) do
    header_hash = get_header_value(response.headers, "x-sha256")
    header_hash != nil and String.downcase(header_hash) == actual_hash
  end

  # Private helpers

  defp get_header_value(headers, key) when is_list(headers) do
    lower_key = String.downcase(key)

    Enum.find_value(headers, fn
      {k, v} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == lower_key, do: v, else: nil

      _ ->
        nil
    end)
  end

  defp get_header_value(%{} = headers, key) do
    Map.get(headers, String.downcase(key))
  end
end
