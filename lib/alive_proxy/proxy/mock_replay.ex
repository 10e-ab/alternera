defmodule AliveProxy.Proxy.MockReplay do
  @moduledoc """
  Handles mock/replay functionality for the proxy.
  When a request contains the TIONDE-MOCK-REQUESTID header, this module
  retrieves the original response from the database and returns it instead
  of forwarding the request to the upstream server.
  """

  require Logger
  alias AliveProxy.Proxy.{ProxyRequest, ProxyResponse}
  alias AliveProxy.BodyStorage

  @mock_header "tionde-mock-requestid"
  @mock_header_uppercase "TIONDE-MOCK-REQUESTID"

  @doc """
  Checks if a request has the mock header.
  Returns {:mock, request_id} if present, :no_mock otherwise.
  """
  def check_mock_header(headers) when is_map(headers) do
    # Check for the header in various cases
    request_id =
      Map.get(headers, @mock_header) ||
        Map.get(headers, @mock_header_uppercase) ||
        Map.get(headers, "Tionde-Mock-RequestId") ||
        Map.get(headers, "Tionde-Mock-Requestid")

    if request_id do
      {:mock, request_id}
    else
      :no_mock
    end
  end

  def check_mock_header(_), do: :no_mock

  @doc """
  Retrieves a mocked response for the given request ID.
  Returns {:ok, response_map} or {:error, reason}
  """
  def get_mocked_response(request_id) do
    with {:ok, request} <- fetch_request(request_id),
         {:ok, response} <- fetch_response(request.id),
         {:ok, response_body} <- retrieve_response_body(response) do
      {:ok, build_mock_response(request, response, response_body)}
    else
      {:error, :request_not_found} ->
        {:error, :request_not_found, "No request found with ID: #{request_id}"}

      {:error, :response_not_found} ->
        {:error, :response_not_found,
         "Request found but no response available for ID: #{request_id}"}

      {:error, reason} ->
        {:error, :retrieval_error, "Failed to retrieve mocked response: #{inspect(reason)}"}
    end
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

  # Private functions

  defp fetch_request(request_id) do
    case Ash.get(ProxyRequest, request_id,
           load: [:response],
           actor: :system,
           authorize?: false
         ) do
      {:ok, request} when not is_nil(request) ->
        {:ok, request}

      {:ok, nil} ->
        {:error, :request_not_found}

      {:error, _} ->
        {:error, :request_not_found}
    end
  end

  defp fetch_response(request_id) do
    # First try to get it from the preloaded relationship
    case Ash.get(ProxyRequest, request_id,
           load: [:response],
           actor: :system,
           authorize?: false
         ) do
      {:ok, request} when not is_nil(request.response) ->
        {:ok, request.response}

      {:ok, _request} ->
        # If not preloaded, query directly
        import Ash.Query

        query =
          ProxyResponse
          |> filter(request_id == ^request_id)
          |> limit(1)

        case Ash.read(query, actor: :system, authorize?: false) do
          {:ok, [response | _]} -> {:ok, response}
          {:ok, []} -> {:error, :response_not_found}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retrieve_response_body(response) do
    case response.storage_type do
      :inline_text ->
        {:ok, response.text_body || ""}

      :inline_binary ->
        {:ok, response.binary_body || ""}

      :file ->
        if response.body_file_path do
          BodyStorage.retrieve_body(%{
            storage_type: :file,
            file_path: response.body_file_path
          })
        else
          {:ok, ""}
        end

      nil ->
        # No body stored
        {:ok, ""}

      _ ->
        Logger.warning("Unknown storage type: #{inspect(response.storage_type)}")
        {:ok, ""}
    end
  end

  defp build_mock_response(request, response, body) do
    %{
      status_code: response.status_code,
      headers: response.headers || %{},
      body: body,
      # Metadata about the mock
      metadata: %{
        original_request_id: request.id,
        original_url: request.url,
        original_method: request.method,
        original_timestamp: request.requested_at,
        original_response_time_ms: response.response_time_ms,
        mocked_at: DateTime.utc_now()
      }
    }
  end

  defp prepare_response_headers(mock_response) do
    # Start with original headers as a map
    original_headers = mock_response.headers || %{}

    # Add mock metadata headers
    metadata_headers = %{
      "X-Tionde-Mocked" => "true",
      "X-Tionde-Original-Request-Id" => to_string(mock_response.metadata.original_request_id),
      "X-Tionde-Original-Timestamp" => to_string(mock_response.metadata.original_timestamp),
      "X-Tionde-Original-Method" => mock_response.metadata.original_method,
      "X-Tionde-Original-Url" => mock_response.metadata.original_url,
      "X-Tionde-Mocked-At" => to_string(mock_response.metadata.mocked_at)
    }

    # Add original response time if available
    metadata_headers =
      if mock_response.metadata.original_response_time_ms do
        Map.put(
          metadata_headers,
          "X-Tionde-Original-Response-Time-Ms",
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
        "X-Tionde-Mock-Error" => ["true"]
      },
      body: body
    }
  end
end
