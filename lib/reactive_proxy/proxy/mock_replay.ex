defmodule ReactiveProxy.Proxy.MockReplay do
  @moduledoc """
  DEPRECATED: This module provides backward compatibility for the old mock system.
  New code should use ReactiveProxy.Testing.TestExecutor instead.

  Handles mock/replay functionality for the proxy.
  When a request contains the REACTIVE-MOCK-REQUESTID header, this module
  retrieves the mocked response from the mocks table or the original response
  from the database and returns it instead of forwarding the request to the upstream server.
  """

  require Logger
  alias ReactiveProxy.Testing.{TestMatcher, TestExecutor}

  @doc """
  Checks if a request has the mock header.
  Returns {:mock, mock_id} if present, :no_mock otherwise.

  This now delegates to the new TestMatcher for header checking.
  """
  def check_mock_header(headers) when is_map(headers) do
    # Delegate to new test matcher
    case TestMatcher.check_test_header(headers) do
      {:test_id, test_id} ->
        # Return in old format for compatibility
        {:mock, test_id}

      :no_header ->
        :no_mock
    end
  end

  def check_mock_header(_), do: :no_mock

  @doc """
  Retrieves a mocked response for the given mock ID.
  Returns {:ok, response_map} or {:error, reason}

  This now delegates to the new TestExecutor for compatibility.
  """
  def get_mocked_response(mock_id) do
    Logger.info(
      "[MockReplay] Looking for mock/test with ID: #{mock_id} (delegating to new system)"
    )

    # Try the new test system first
    tenant_id = get_tenant_from_context()

    case TestExecutor.get_test_response(mock_id, tenant_id) do
      {:ok, response_map} ->
        {:ok, response_map}

      {:error, :test_not_found} ->
        # Old mock system is disabled - only use new test system
        Logger.warning("[MockReplay] Test not found with ID #{mock_id}")
        {:error, :not_found, "Test not found with ID: #{mock_id}"}

      {:error, :test_disabled} ->
        Logger.warning("[MockReplay] Test is disabled: #{mock_id}")
        {:error, :test_disabled, "Test is disabled: #{mock_id}"}

      {:error, :not_a_mock} ->
        Logger.warning("[MockReplay] Test is not a mock type: #{mock_id}")
        {:error, :not_a_mock, "Test is not a mock type: #{mock_id}"}

      error ->
        Logger.error("[MockReplay] Unexpected error: #{inspect(error)}")
        {:error, :unknown, "Failed to retrieve test: #{inspect(error)}"}
    end
  end

  # Removed unused function get_legacy_mock_response/1

  defp get_tenant_from_context do
    # Try to get tenant from process dictionary or context
    # For now, hardcode the default tenant since we only have one
    # TODO: Get this from the request context or authentication
    Process.get(:tenant_id) || "88db662f-f514-439a-b1cc-11c0c67085bb"
  end

  @doc """
  Creates a Req.Response struct from the mocked data for sending to client.
  """
  def create_req_response(mock_response) do
    %Req.Response{
      status: mock_response.status_code,
      headers: prepare_response_headers(mock_response),
      body: mock_response.body
    }
  end

  @doc """
  Creates an error response for mock failures.
  """
  def create_error_response(status_code, error_message, request_id \\ nil) do
    body =
      Jason.encode!(%{
        error: error_message,
        request_id: request_id,
        timestamp: DateTime.utc_now()
      })

    %Req.Response{
      status: status_code,
      headers: %{
        "Content-Type" => ["application/json"],
        "Reactive-Proxy-Mock-Error" => ["true"]
      },
      body: body
    }
  end

  # Private functions

  # Removed unused function retrieve_mock_response_body/1

  # Removed unused function build_mock_response_from_mock/2

  defp prepare_response_headers(mock_response) do
    # Start with original headers as a map
    # Convert from UI structured format to flat format if needed
    original_headers =
      case mock_response.headers do
        nil ->
          %{}

        headers when is_map(headers) ->
          # Check if headers are in UI structured format (map values are maps with "name", "value", etc.)
          # or flat format (map values are strings or lists)
          headers
          |> Enum.reduce(%{}, fn {key, value}, acc ->
            case value do
              # UI structured format with numbered keys: "item_0" => %{"name" => "header", "value" => "val", ...}
              # or direct format: "header-name" => %{"name" => "header", "value" => "val", ...}
              %{"name" => name, "value" => val, "enabled" => enabled} when enabled == true ->
                Map.put(acc, name, val)

              # Also handle when enabled is a string "true" instead of boolean
              %{"name" => name, "value" => val, "enabled" => "true"} ->
                Map.put(acc, name, val)

              # Already flat format
              val when is_binary(val) or is_list(val) ->
                Map.put(acc, key, val)

              # Disabled header or other format - skip
              _ ->
                acc
            end
          end)

        _ ->
          %{}
      end

    # Add mock metadata headers
    # Handle both test_id (new system) and mock_id (old system)
    mock_or_test_id = mock_response.metadata[:test_id] || mock_response.metadata[:mock_id]

    usage_count =
      mock_response.metadata[:match_count] || mock_response.metadata[:mock_usage_count] || 0

    metadata_headers = %{
      "Reactive-Proxy-Mocked" => "true",
      "Reactive-Proxy-Mock-Id" => to_string(mock_or_test_id),
      "Reactive-Proxy-Mock-Usage-Count" => to_string(usage_count),
      "Reactive-Proxy-Original-Request-Id" =>
        to_string(Map.get(mock_response.metadata, :original_request_id, "")),
      "Reactive-Proxy-Original-Timestamp" =>
        to_string(Map.get(mock_response.metadata, :original_timestamp, "")),
      "Reactive-Proxy-Original-Method" => Map.get(mock_response.metadata, :original_method, ""),
      "Reactive-Proxy-Original-Url" => Map.get(mock_response.metadata, :original_url, ""),
      "Reactive-Proxy-Mocked-At" => to_string(Map.get(mock_response.metadata, :mocked_at, ""))
    }

    # Add mock/test name if present (handle both old and new system)
    mock_or_test_name = mock_response.metadata[:test_name] || mock_response.metadata[:mock_name]

    metadata_headers =
      maybe_put_header(metadata_headers, "Reactive-Proxy-Mock-Name", mock_or_test_name)

    # Add original response time if available
    original_response_time =
      Map.get(mock_response.metadata, :original_response_time_ms) ||
        Map.get(mock_response.metadata, :response_time_ms)

    metadata_headers =
      if original_response_time do
        Map.put(
          metadata_headers,
          "Reactive-Proxy-Original-Response-Time-Ms",
          to_string(original_response_time)
        )
      else
        metadata_headers
      end

    # Merge headers, with metadata headers taking precedence
    merged_headers = Map.merge(original_headers, metadata_headers)

    # Convert to map with list values for Req.Response
    # Headers in Req.Response are expected to be a map where values are lists
    Enum.into(merged_headers, %{}, fn {k, v} ->
      # Ensure value is a list
      value_list = if is_list(v), do: v, else: [v]
      {k, value_list}
    end)
  end

  defp maybe_put_header(headers, _key, nil), do: headers
  defp maybe_put_header(headers, _key, ""), do: headers
  defp maybe_put_header(headers, key, value), do: Map.put(headers, key, to_string(value))
end
