defmodule AlterneraProxy.Integration.PipelinePathTemplateH1Test do
  @moduledoc """
  Path templates at the HTTP/1.1 reverse door (spec 056 S3,
  `contracts/path-templates.md`, FR-050 and FR-051).

    * A pivotless pipeline on `/echo/{word}` answers with a Respond whose
      body is `${path.word}`: the segment, decoded.
    * A pipeline on `/parts/{id}` calls a backend with a Request step whose
      URL is built from `${path.id}`: the value is encoded again in the URL
      it calls, `/` included (`x/y` goes out as `x%2Fy`), since it was one
      segment of the request path. The forward side is stubbed
      (`:forward_call`), so the test sees the URL the step called.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo, and the forward-call stub is installed through the
  # application env.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers

  alias AlterneraProxy.Pipelines

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # The step runs in the door's processes, not under the test, so the
    # test's pid comes from the application env.
    @impl true
    def request(call, _opts) do
      send(Application.fetch_env!(:alternera_proxy, :path_template_test_pid), {:called, call})
      {:ok, %{status: 200, headers: [], body: "part", exchange_id: "child"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)
    Application.put_env(:alternera_proxy, :path_template_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :path_template_test_pid)

      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("template")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    user =
      AlterneraProxy.TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    %{http_port: listeners.http_port, tenant: tenant, host: host, user: user, upstream: upstream}
  end

  defp add(ctx, name, template, flow) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: name,
      host_pattern: ctx.host,
      enabled: true,
      priority: 10,
      conditions: [%{"type" => "path", "operator" => "template", "pattern" => template}],
      flow: flow
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  test "a Respond answers with ${path.word}, decoded", ctx do
    add(ctx, "echo", "/echo/{word}", [
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "${path.word}", "content_type" => "text/plain"}
      }
    ])

    assert {:ok, response} =
             h1_request(ctx.http_port, "GET", "/echo/hej%20d%C3%A5", [{"Host", ctx.host}])

    assert response.status == 200
    assert response.body == "hej då"
    assert upstream_connection_count(ctx.upstream) == 0
  end

  test "a path that does not fit the template is not matched", ctx do
    add(ctx, "echo", "/echo/{word}", [
      %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200, "body" => "x"}}
    ])

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/echo/a/b", [{"Host", ctx.host}])
    assert response.body == "upstream-ok"
  end

  test "an encoded CR LF in the segment does not match, so no step sees it", ctx do
    add(ctx, "echo", "/echo/{word}", [
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{
          "status" => 200,
          "body" => "x",
          "headers" => [%{"name" => "X-Word", "value" => "${path.word}"}]
        }
      }
    ])

    assert {:ok, response} =
             h1_request(ctx.http_port, "GET", "/echo/x%0d%0aSet-Cookie:%20a=b", [
               {"Host", ctx.host}
             ])

    assert response.body == "upstream-ok"
    refute header_value(response.headers, "set-cookie")
  end

  test "a Request URL built from ${path.id} encodes the value again", ctx do
    add(ctx, "parts", "/parts/{id}", [
      %{
        "id" => "lookup",
        "plugin" => "request",
        "settings" => %{
          "method" => "GET",
          "url" => "https://service.example/items/${path.id}",
          "proxy_user_id" => ctx.user.id,
          "target" => %{"in" => "vars", "name" => "part"}
        }
      },
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "${var.part}"}
      }
    ])

    assert {:ok, response} =
             h1_request(ctx.http_port, "GET", "/parts/x%2Fy", [{"Host", ctx.host}])

    assert response.status == 200
    assert response.body == "part"
    assert_received {:called, %{url: url}}
    assert url == "https://service.example/items/x%2Fy"
  end
end
