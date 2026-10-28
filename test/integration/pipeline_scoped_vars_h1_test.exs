defmodule AlterneraProxy.Integration.PipelineScopedVarsH1Test do
  @moduledoc """
  Each pipeline's own variables at the HTTP/1.1 reverse door (spec 063
  S3, V8): two nested pipelines write `x` in Before and copy `${var.x}`
  into a response header in After (`AlterneraProxy.ScopedVarsPipelines`);
  each header carries its own pipeline's value across the request and
  response phases.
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
    host = unique_hostname("scoped-h1")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    for attrs <- AlterneraProxy.ScopedVarsPipelines.all() do
      insert_pipeline(Map.merge(%{tenant_id: tenant.id, host_pattern: host}, attrs))
    end

    Pipelines.Engine.clear_cache(tenant.id)
    %{http_port: listeners.http_port, host: host}
  end

  test "each pipeline reads its own x", ctx do
    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/scoped/a", [{"Host", ctx.host}])

    assert response.status == 200
    assert header_value(response.headers, "x-inner") == "from-inner"
    assert header_value(response.headers, "x-outer") == "from-outer"
  end
end
