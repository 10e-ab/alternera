defmodule AlterneraProxy.Proxy.Streaming.H2TransformSourceTargetTest do
  @moduledoc """
  A Transform step with a source and a target (`Plugin.Location`)
  through the H2 codec: the exchange (`Pipelines.Runner.exchange/1`)
  travels from the request phase to the response phases, a body step's
  header writes reach the head that is forwarded (named in lower case, as
  HTTP/2 requires), and a variable set on the request is read on the
  response.

  async: false — the codec reads the tenant's settings from the global
  cache.
  """

  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines

  # Reports the request it got and answers with the JSON in the request's
  # `x-answer` header (base64), or `{"ok":true}`.
  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(Keyword.fetch!(opts, :parent), {:upstream, conn.req_headers, body})

      answer =
        case Plug.Conn.get_req_header(conn, "x-answer") do
          [encoded] -> Base.decode64!(encoded)
          [] -> ~s({"ok":true})
        end

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, answer)
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    tenant =
      AlterneraProxy.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({EchoPlug, parent: self()})}"}
  end

  defp create_pipeline(tenant, steps) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "source and target #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      on_receive: for({:on_receive, node} <- steps, do: node),
      on_send: for({:on_send, node} <- steps, do: node)
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  # `{section, node}`: the step in the section its side runs in.
  defp transform(direction, source, target) do
    {section(direction),
     %{"plugin" => "transform", "settings" => %{"source" => source, "target" => target}}}
  end

  defp section("request"), do: :on_receive
  defp section("response"), do: :on_send

  defp header(side, name), do: %{"in" => "#{side}_headers", "name" => name}
  defp body(side, path), do: %{"in" => "#{side}_body", "path" => path}
  defp var(name), do: %{"in" => "vars", "name" => name}

  # Sends a POST with `body` and `extra` headers; the upstream answers
  # `answer`. Returns the response body and headers the client got.
  defp post(ctx, body, extra \\ [], answer \\ nil) do
    conn = connect(ctx.tenant.id)
    answer_header = if answer, do: [{"x-answer", Base.encode64(answer)}], else: []
    headers = post_headers(ctx.authority, "/orders") ++ extra ++ answer_header
    conn = send_request(conn, 1, headers, body)
    {_conn, "200", response_body, response_headers} = read_response(conn, 1)
    {response_body, response_headers}
  end

  defp upstream do
    assert_receive {:upstream, headers, body}, 3_000
    {headers, body}
  end

  defp value(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  test "a request header into a request body field", ctx do
    create_pipeline(ctx.tenant, [
      transform("request", header("request", "x-user-id"), body("request", "user.id"))
    ])

    post(ctx, ~s({"a":1}), [{"x-user-id", "42"}])

    {_headers, body} = upstream()
    assert body == ~s({"a":1,"user":{"id":"42"}})
  end

  test "a Set step's head and body writes both go upstream", ctx do
    create_pipeline(ctx.tenant, [
      {:on_receive,
       %{
         "plugin" => "set",
         "settings" => %{
           "values" => [
             %{"to" => header("request", "x-env"), "value" => "staging"},
             %{"to" => body("request", "user.id"), "from" => header("request", "x-user-id")}
           ]
         }
       }}
    ])

    post(ctx, ~s({"a":1}), [{"x-user-id", "42"}])

    {headers, body} = upstream()
    assert body == ~s({"a":1,"user":{"id":"42"}})
    assert value(headers, "x-env") == "staging"
  end

  test "a request body field into a request header that goes upstream", ctx do
    create_pipeline(ctx.tenant, [
      transform("request", body("request", "order.id"), header("request", "X-Order"))
    ])

    post(ctx, ~s({"order":{"id":7}}))

    {headers, body} = upstream()
    assert value(headers, "x-order") == "7"
    assert body == ~s({"order":{"id":7}})
  end

  test "a variable set on the request becomes a response header", ctx do
    create_pipeline(ctx.tenant, [
      transform("request", header("request", "x-trace"), var("trace")),
      transform("response", var("trace"), header("response", "x-trace-echo"))
    ])

    {_body, headers} = post(ctx, "{}", [{"x-trace", "t-1"}])
    assert value(headers, "x-trace-echo") == "t-1"
  end

  test "a response body field into a response header", ctx do
    create_pipeline(ctx.tenant, [
      transform("response", body("response", "id"), header("response", "X-Id"))
    ])

    {body, headers} = post(ctx, "{}", [], ~s({"id":"r-9"}))
    assert body == ~s({"id":"r-9"})
    assert value(headers, "x-id") == "r-9"
  end
end
