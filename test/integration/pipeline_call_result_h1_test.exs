defmodule AlterneraProxy.Integration.PipelineCallResultH1Test do
  @moduledoc """
  A Call as a pivotless flow's only step, at the HTTP/1.1 reverse door
  (spec 056 S4, `contracts/call-inputs-return.md` case 8, FR-063): the
  callee's result is the response, and the response sides of the
  pipelines outside run on it. The upstream is not dialed.

  Pipeline A (priority 10) wraps C (100) with an onion that appends its
  letter to the response header `x-back`. C's Implementation is one Call
  step whose To row writes its result as the response body; the callee
  matches no request of its own (another host) and returns
  `part <input.id>`.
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

  defp append_response(letter),
    do: %{
      "id" => "back-#{letter}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return (res.headers["x-back"] or "") .. "#{letter}"|,
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "x-back"}}
        ]
      }
    }

  defp path_is(prefix),
    do: [%{"type" => "path", "operator" => "starts_with", "pattern" => prefix}]

  defp add(ctx, name, priority, host, prefix, sections) do
    pipeline =
      insert_pipeline(
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            name: name,
            host_pattern: host,
            enabled: true,
            priority: priority,
            conditions: path_is(prefix),
            before: [],
            implementation: [],
            after: []
          },
          sections
        )
      )

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    pipeline
  end

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("callres")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    %{http_port: listeners.http_port, tenant: tenant, host: host, upstream: upstream}
  end

  test "case 8: the callee's result is the response; A's response side runs on it", ctx do
    callee =
      add(ctx, "get item", 50, "callee.invalid", "/", %{
        implementation: [
          %{
            "id" => "return",
            "plugin" => "return",
            "settings" => %{"value" => "part ${input.id}"}
          }
        ]
      })

    add(ctx, "A", 10, ctx.host, "/eight", %{
      implementation: [%{"id" => "next", "plugin" => "continue"}],
      after: [append_response("a")]
    })

    add(ctx, "C", 100, ctx.host, "/eight", %{
      implementation: [
        %{
          "id" => "get",
          "plugin" => "call",
          "settings" => %{
            "pipeline_id" => callee.id,
            "inputs" => [%{"name" => "id", "value" => "AB-12"}],
            "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
          }
        }
      ]
    })

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/eight", [{"Host", ctx.host}])

    assert response.status == 200
    assert response.body == "part AB-12"
    assert header_value(response.headers, "x-back") == "a"
    assert upstream_connection_count(ctx.upstream) == 0
  end
end
