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

  A call stub is checked only when it holds the request it answers: one
  written by hand (the test's text, the editor, a tool) holds an answer and
  no request, and read as a mock it was `GET /` on any host, so any page at
  `/` was a newer version of it. A call to a plugin host
  (`PluginHosts.HttpCall`, a Camel step's call to its Camel host) is the
  same request only when it is to the same route with the same inputs:
  several steps POST to one host's `/ops/main`, told apart by
  `Alternera-Definition` (the route they wrote) and what they pass it in
  `Alternera-Headers`, `Alternera-Properties` and `Alternera-Inputs` (the
  company in `Alternera-Headers` picks the database). Those headers are
  conditions of the stub's view (`call_identity_headers/0`), and
  `Alternera-Definition` is part of the endpoint
  (`RequestIdentity.endpoint_header?/1`), so another route's calls are not
  even drift evidence. The port of a plugin host is a member's loopback
  port, which changes when the host restarts and differs between the
  members of its pool; the host name (the host's name and the tenant's id
  under the plugin's suffix, `ReservedUpstreams`) already names the host,
  so the view of a call to one has no port condition.

  `id` is the stub's id: candidates are owned by the stub
  (`TestUpdateCandidate.pipeline_test_stub_id`, `Testing.StalenessOwner`).

  How a stub's answer is compared is the test's `staleness`
  (`Testing.StubStaleness`, `Testing.StubDiff`): the view carries it with
  the stub's `kind`, `step_id` and own pipeline (`stub_pipeline_id`, the
  owner's or a called pipeline's; `pipeline_id` is the owner's), and
  `watched_headers`, nil until `StubDiff.prepare/1` reads which response
  headers the pipelines read of the answer. `last_updated_from_exchange_id`
  is the exchange the saved answer came from (the last update's, else the
  one the test was saved from), as a mock's is.
  """

  alias AlterneraProxy.ReservedUpstreams
  require Logger

  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.TestFromExchange

  defstruct [
    :id,
    :tenant_id,
    :pipeline_test_id,
    :pipeline_id,
    :kind,
    :stub_pipeline_id,
    :step_id,
    :staleness,
    :watched_headers,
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
    :last_updated_from_exchange_id,
    :updated_at,
    type: :mock,
    enabled: true
  ]

  @type t :: %__MODULE__{}

  # The headers of a plugin host call that say which route it runs and with
  # what (`PluginHosts.HttpCall`); `Alternera-Deadline-Ms` is the call's time
  # left, not its identity.
  @call_identity_headers ~w(alternera-definition alternera-headers alternera-properties alternera-inputs)

  @doc """
  The request headers that make a call stub's request what it is, beside
  its method, URL, query and body: a plugin host call's route and inputs.
  """
  @spec call_identity_headers() :: [String.t()]
  def call_identity_headers, do: @call_identity_headers

  @doc """
  Whether the staleness check can read `stub`: a whole, final answer and,
  for a call stub, the request it answers (a URL with a host), without
  which there is nothing to find newer traffic by.
  """
  @spec checkable?(PipelineTestStub.t()) :: boolean()
  def checkable?(%PipelineTestStub{} = stub),
    do:
      is_integer(stub.status_code) and stub.response_is_truncated != true and
        recorded_request?(stub)

  defp recorded_request?(%PipelineTestStub{kind: :call, url: url, method: method} = stub)
       when is_binary(url) and is_binary(method) do
    match?(%URI{host: host} when is_binary(host) and host != "", URI.parse(url))
  rescue
    error ->
      Logger.warning(
        "[StubView] Stub #{stub.id} has a URL that does not parse; it is not checked: " <>
          Exception.message(error)
      )

      false
  end

  defp recorded_request?(%PipelineTestStub{kind: :call}), do: false
  defp recorded_request?(_upstream), do: true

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
      stub_pipeline_id: stub.pipeline_id,
      step_id: stub.step_id,
      staleness: test.staleness || %{},
      name: test.name,
      host_pattern: params.host_pattern,
      conditions: identity_conditions(stub.kind, params.conditions, request),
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
      # The exchange the saved answer is (the last update's, else the one
      # the test was saved from): the check reads no traffic older than it.
      last_updated_from_exchange_id:
        stub.last_updated_from_exchange_id || stub.source_exchange_id,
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

  # A call stub's view: no port for a plugin host (its port is a member's,
  # see the module doc), and a condition on each identity header the call
  # sent. The upstream stub's request is the client's, which carries none.
  defp identity_conditions(:call, conditions, request) do
    plugin_host? = ReservedUpstreams.reserved?(host(request.url))

    kept =
      conditions
      |> Enum.sort_by(fn {key, _condition} -> String.to_integer(key) end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.reject(&(plugin_host? and &1["type"] == "port"))

    headers =
      for {name, value} <- request.request_headers,
          String.downcase(to_string(name)) in @call_identity_headers,
          is_binary(value),
          do: %{"type" => "header", "field" => name, "operator" => "equals", "value" => value}

    (kept ++ headers)
    |> Enum.with_index()
    |> Map.new(fn {condition, index} -> {Integer.to_string(index), condition} end)
  end

  defp identity_conditions(_upstream, conditions, _request), do: conditions

  # A stub written by hand has no URL: its view is still built (to dismiss
  # or review an update it got before such stubs were skipped).
  defp host(url) when is_binary(url), do: URI.parse(url).host || ""
  defp host(_none), do: ""

  defp query_params(url) when is_binary(url) do
    case URI.parse(url).query do
      nil -> %{}
      query -> URI.decode_query(query)
    end
  rescue
    error ->
      Logger.warning("[StubView] A query string that does not parse: #{Exception.message(error)}")
      %{}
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
