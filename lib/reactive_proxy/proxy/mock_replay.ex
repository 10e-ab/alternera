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
  alias ReactiveProxy.Proxy.Mock
  alias ReactiveProxy.Testing.{TestMatcher, TestExecutor}
  alias ReactiveProxy.BodyStorage

  @mock_header "reactive-mock-id"
  @mock_header_uppercase "REACTIVE-MOCK-ID"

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
    Logger.info("[MockReplay] Looking for mock/test with ID: #{mock_id} (delegating to new system)")

    # Try the new test system first
    tenant_id = get_tenant_from_context()

    case TestExecutor.get_test_response(mock_id, tenant_id) do
      {:ok, response_map} ->
        {:ok, response_map}

      {:error, :test_not_found} ->
        # Fallback to old mock system for backward compatibility during migration
        get_legacy_mock_response(mock_id)

      error ->
        error
    end
  end

  defp get_legacy_mock_response(mock_id) do
    Logger.info("[MockReplay] Falling back to legacy mock system for ID: #{mock_id}")

    # Get the mock directly by ID
    case Ash.get(Mock, mock_id, actor: :system, authorize?: false) do
      {:ok, mock} when not is_nil(mock) and mock.enabled == true ->
        Logger.info("[MockReplay] Found enabled legacy mock with ID #{mock_id}")

        # Increment the mock usage count asynchronously
        Task.start(fn ->
          case Ash.update(mock, %{},
                 action: :increment_mock_count,
                 actor: :system,
                 authorize?: false
               ) do
            {:ok, updated_mock} ->
              Logger.info("[MockReplay] Updated mock count to #{updated_mock.mock_count}")

            {:error, error} ->
              Logger.error("[MockReplay] Failed to update mock count: #{inspect(error)}")
          end
        end)

        # Build response from mock data
        with {:ok, response_body} <- retrieve_mock_response_body(mock) do
          {:ok, build_mock_response_from_mock(mock, response_body)}
        else
          {:error, reason} ->
            Logger.error("[MockReplay] Failed to retrieve mock body: #{inspect(reason)}")
            {:error, :retrieval_error, "Failed to retrieve mock body: #{inspect(reason)}"}
        end

      {:ok, mock} when not is_nil(mock) ->
        Logger.warning("[MockReplay] Mock #{mock_id} is disabled")
        {:error, :mock_disabled, "Mock #{mock_id} is disabled"}

      _ ->
        Logger.warning("[MockReplay] Mock not found with ID #{mock_id}")
        {:error, :mock_not_found, "Mock not found with ID: #{mock_id}"}
    end
  end

  defp get_tenant_from_context do
    # Try to get tenant from process dictionary or context
    Process.get(:tenant_id)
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
        "X-Reactive-Mock-Error" => ["true"]
      },
      body: body
    }
  end

  # Private functions

  defp retrieve_mock_response_body(mock) do
    case mock.response_storage_type do
      :inline_text ->
        {:ok, mock.response_text_body || ""}

      :inline_binary ->
        {:ok, mock.response_binary_body || ""}

      :file ->
        if mock.response_body_file_path do
          BodyStorage.retrieve_body(%{
            storage_type: :file,
            file_path: mock.response_body_file_path
          })
        else
          {:ok, ""}
        end

      nil ->
        # No body stored
        {:ok, ""}

      _ ->
        Logger.warning("Unknown storage type: #{inspect(mock.response_storage_type)}")
        {:ok, ""}
    end
  end

  defp build_mock_response_from_mock(mock, body) do
    %{
      status_code: mock.status_code,
      headers: mock.response_headers || %{},
      body: body,
      # Metadata about the mock
      metadata: %{
        original_request_id: mock.created_from_request_id,
        original_url: mock.url,
        original_method: mock.method,
        original_timestamp: mock.inserted_at,
        original_response_time_ms: mock.response_time_ms,
        mocked_at: DateTime.utc_now(),
        mock_id: mock.id,
        mock_name: mock.name,
        mock_usage_count: (mock.mock_count || 0) + 1
      }
    }
  end

  defp prepare_response_headers(mock_response) do
    # Start with original headers as a map
    original_headers = mock_response.headers || %{}

    # Add mock metadata headers
    metadata_headers = %{
      "X-Reactive-Mocked" => "true",
      "X-Reactive-Mock-Id" => to_string(mock_response.metadata.mock_id),
      "X-Reactive-Mock-Usage-Count" => to_string(mock_response.metadata.mock_usage_count),
      "X-Reactive-Original-Request-Id" =>
        to_string(mock_response.metadata.original_request_id || ""),
      "X-Reactive-Original-Timestamp" =>
        to_string(mock_response.metadata.original_timestamp || ""),
      "X-Reactive-Original-Method" => mock_response.metadata.original_method || "",
      "X-Reactive-Original-Url" => mock_response.metadata.original_url || "",
      "X-Reactive-Mocked-At" => to_string(mock_response.metadata.mocked_at)
    }

    # Add mock name if present
    metadata_headers =
      maybe_put_header(metadata_headers, "X-Reactive-Mock-Name", mock_response.metadata.mock_name)

    # Add original response time if available
    metadata_headers =
      if mock_response.metadata.original_response_time_ms do
        Map.put(
          metadata_headers,
          "X-Reactive-Original-Response-Time-Ms",
          to_string(mock_response.metadata.original_response_time_ms)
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
