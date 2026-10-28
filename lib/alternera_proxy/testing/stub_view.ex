defmodule AlterneraProxy.Testing.StubView do
  @moduledoc """
  A pipeline test's stub as the staleness check reads a mock (spec 067 S7,
  research R8): the mock's fields, built from the stub's recorded request
  and answer by `TestFromExchange.params/4`, so `SimilarityMatcher`,
  `RequestIdentity`, `ResponseDiffer`, `IgnoreRuleMatcher` and
  `DismissedChanges` take it as they take a mock.

  The relevance gate matches recorded traffic on the same method, host and
  path (the `host_pattern` and the method and path conditions `params/4`
  derives), equal query parameters and, for POST, PUT and PATCH, equal
  bodies (FR-042, FR-044). A call stub's request is the call as the Request
  step sent it, which is how its exchange is recorded. The upstream stub's
  is the test's input, the request as the client sent it: recorded traffic
  keeps the client's URL in `url` (a target a pipeline moved is only in
  `forwarded_url`), so traffic through the same pipelines is found by the
  client's request. The answer is the upstream's before any response step
  (FR-043). The ignore rules are the pipeline test's.

  `id` is the stub's id: candidates are owned by the stub
  (`TestUpdateCandidate.pipeline_test_stub_id`, `Testing.StalenessOwner`).
  """

  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.TestFromExchange

  defstruct [
    :id,
    :tenant_id,
    :pipeline_test_id,
    :pipeline_id,
    :kind,
    :name,
    :host_pattern,
    :conditions,
    :method,
    :url,
    :request_headers,
    :query_params,
    :request_text_body,
    :request_binary_body,
    :request_body_file_path,
    :request_content_type,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_binary_body,
    :response_body_file_path,
    :response_content_type,
    :response_body_size,
    :response_storage_type,
    :response_content_encoding,
    :ignored_diff_patterns,
    :environment_id,
    :update_available,
    :last_staleness_check_at,
    :updated_at,
    type: :mock,
    enabled: true
  ]

  @type t :: %__MODULE__{}

  @doc "Whether the staleness check can read `stub`: a whole, final answer."
  @spec checkable?(PipelineTestStub.t()) :: boolean()
  def checkable?(%PipelineTestStub{} = stub),
    do: is_integer(stub.status_code) and stub.response_is_truncated != true

  @doc "`stub` of `test` as a mock."
  @spec new(PipelineTestStub.t(), PipelineTest.t()) :: t()
  def new(%PipelineTestStub{} = stub, %PipelineTest{} = test) do
    request = request(stub, test)
    params = TestFromExchange.params(as_exchange(stub, request), :mock, stub.tenant_id)

    %__MODULE__{
      id: stub.id,
      tenant_id: stub.tenant_id,
      pipeline_test_id: test.id,
      pipeline_id: test.pipeline_id,
      kind: stub.kind,
      name: test.name,
      host_pattern: params.host_pattern,
      conditions: params.conditions,
      method: request.method,
      url: request.url,
      request_headers: request.request_headers,
      query_params: request.query_params,
      request_text_body: request.request_text_body,
      request_binary_body: request.request_binary_body,
      request_body_file_path: request.request_body_file_path,
      request_content_type: request.request_content_type,
      status_code: stub.status_code,
      response_headers: stub.response_headers || %{},
      response_text_body: stub.response_text_body,
      response_binary_body: stub.response_binary_body,
      response_body_file_path: stub.response_body_file_path,
      response_content_type: stub.response_content_type,
      response_body_size: stub.response_body_size,
      response_storage_type: stub.response_storage_type,
      response_content_encoding: stub.response_content_encoding,
      ignored_diff_patterns: test.ignored_diff_patterns,
      update_available: stub.update_available,
      last_staleness_check_at: stub.last_staleness_check_at,
      updated_at: stub.updated_at
    }
  end

  defp request(%PipelineTestStub{kind: :upstream}, %PipelineTest{input: input}) do
    url = input["url"]
    body = input["body"]

    %{
      method: String.upcase(input["method"] || "GET"),
      url: url,
      request_headers: input["headers"] || %{},
      query_params: query_params(url),
      request_text_body: if(is_binary(body) and String.valid?(body), do: body),
      request_binary_body: if(is_binary(body) and not String.valid?(body), do: body),
      request_body_file_path: nil,
      request_content_type: header(input["headers"], "content-type")
    }
  end

  defp request(stub, _test) do
    Map.take(stub, [
      :method,
      :url,
      :request_headers,
      :query_params,
      :request_text_body,
      :request_binary_body,
      :request_body_file_path,
      :request_content_type
    ])
    |> Map.update!(:request_headers, &(&1 || %{}))
    |> Map.update!(:query_params, &(&1 || %{}))
  end

  defp query_params(url) when is_binary(url) do
    case URI.parse(url).query do
      nil -> %{}
      query -> URI.decode_query(query)
    end
  rescue
    _malformed -> %{}
  end

  defp query_params(_url), do: %{}

  defp header(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  # The fields `TestFromExchange.params/4` reads from an exchange. The stub's
  # response headers are the upstream's already: no response step to undo.
  defp as_exchange(stub, request) do
    stub
    |> Map.from_struct()
    |> Map.merge(request)
    |> Map.merge(%{
      id: stub.source_exchange_id,
      request_is_truncated: false,
      response_is_truncated: stub.response_is_truncated,
      client_ip: nil,
      original_response: nil
    })
  end
end
