defmodule AlterneraProxy.Integration.PipelineContextH1Test do
  @moduledoc """
  Context at the HTTP/1.1 reverse door (spec 063 FR-021b, FR-022, C15,
  C16, C19). `request context` (priority 10, a Continue) declares
  `request_id` and writes it in Before from the request header `x-id`;
  the endpoint (priority 100) answers `id=${context.request_id}` and its
  After copies it into `x-endpoint-id`; the wrapper's After copies it
  into `x-wrapper-id`. `outer` (priority 5, a Continue) is entered before
  the owner, so its After reads nothing. The value crosses the request
  and response phases on the exchange's state (`ExchangeMetadata`).
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers

  alias AlterneraProxy.Pipelines

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("context-h1")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    ctx = %{http_port: listeners.http_port, tenant: tenant, host: host}
    Enum.each(AlterneraProxy.ContextPipelines.all(), &add(ctx, &1))
    ctx
  end

  defp add(ctx, attrs) do
    insert_pipeline(Map.merge(%{tenant_id: ctx.tenant.id, host_pattern: ctx.host}, attrs))
    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  test "the wrapper writes it, the endpoint and the wrapper read it, the outer pipeline does not",
       ctx do
    assert {:ok, response} =
             h1_request(ctx.http_port, "GET", "/ctx/a", [{"Host", ctx.host}, {"x-id", "r1"}])

    assert response.status == 200
    assert response.body == "id=r1"
    assert header_value(response.headers, "x-endpoint-id") == "r1"
    assert header_value(response.headers, "x-wrapper-id") == "r1"
    assert header_value(response.headers, "x-outer-id") == "none"
  end

  test "a request without the header: the name is not written, every reader reads missing", ctx do
    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/ctx/a", [{"Host", ctx.host}])

    assert response.status == 200
    assert response.body == "id="
    assert header_value(response.headers, "x-endpoint-id") == "none"
    assert header_value(response.headers, "x-wrapper-id") == "none"
  end
end
