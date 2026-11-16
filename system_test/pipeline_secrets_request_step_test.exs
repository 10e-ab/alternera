# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineSecretsRequestStepTest do
  @moduledoc """
  A Request step's call with secrets (spec 047, T033: V-1, V-2, 046 FR-016),
  in every door × evaluation mode over HTTP/1.1. The call goes out through
  the forward side over a loopback socket pair and is recorded as a child
  exchange of the client's (`parent_exchange_id`); the child resolves the
  secret at its own upstream write.

    1. The secret in the call's path, query and a header: the service
       receives the values; the child exchange and the parent's execution
       row (`summary.calls`) hold the reference, never the value or a token.
    2. The call's body is the request body a step wrote a secret into
       (Transform `json_set`, then `source: request_body`): the service
       receives the value in the body; the child's recorded body holds the
       reference.

  The service is the file's echo upstream; each call carries a fixed
  `x-test-request-id` so its arrival can be looked up.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secrets_request_step_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1])

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.PipelineUpstream
  alias AlterneraProxy.SystemTest.SecretVars
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @key "ST047_RQ_KEY"
  @secret_value "rq-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 RequestSecrets")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    SecretVars.sweep(ctx, "ST047_RQ_")
    SecretVars.create!(ctx, @key, @secret_value, true)

    {:ok, caller} =
      ProxyUser.create(
        %{
          tenant_id: ctx.tenant.id,
          display_name: "ST047 request caller #{System.unique_integer([:positive])}",
          auth_methods: [:password],
          auth_match: :any,
          active: true,
          pipelines_may_act_as: true
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

    SystemTestHelper.ResourceTracker.track_proxy_user(caller.id)
    {:ok, Map.put(ctx, :caller, caller)}
  end

  test "1. the secret in the call's path, query and header", ctx do
    call_id = "rq-head-#{System.unique_integer([:positive])}"
    service = "http://localhost:#{ctx.upstreams.plain.port}"

    H.create_pipeline!(ctx, "head #{ctx.door} #{ctx.mode}", "/rq-head-#{ctx.door}", %{
      on_receive: [
        Map.put(
          request_step(ctx, %{
            "method" => "GET",
            "url" => "#{service}/service/#{SecretVars.ref(@key)}?k=#{SecretVars.ref(@key)}",
            "headers" => [
              %{"name" => "X-Service-Token", "value" => "Bearer #{SecretVars.ref(@key)}"},
              %{"name" => "x-test-request-id", "value" => call_id}
            ],
            "target" => %{"in" => "vars", "name" => "svc"}
          }),
          "id",
          "call-service"
        )
      ]
    })

    response = PipelineMatrix.send!(ctx, path: "/rq-head-#{ctx.door}/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"

    assert [call] = PipelineUpstream.seen(ctx.upstreams, call_id)
    assert URI.decode(call.path) == "/service/#{@secret_value}"
    assert header(call.headers, "x-service-token") == "Bearer #{@secret_value}"

    parent = H.recorded!(ctx, response.test_id)
    assert [child] = children(ctx, parent.id)
    refute_request_leak(child)
    assert URI.decode(child["attributes"]["url"]) =~ "/service/#{SecretVars.ref(@key)}"

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "call-service", "applied")

    # `vars.svc` holds the service's answer, an echo of what it received:
    # the value by design. Everything else in the row must not.
    SecretVars.refute_leak(without_vars(execution), @key, @secret_value, "the parent's execution row")

    calls = inspect(find_calls(execution), printable_limit: :infinity)
    assert URI.decode(calls) =~ SecretVars.ref(@key), "summary.calls: #{calls}"
  end

  test "2. the call's body is a request body a step wrote the secret into", ctx do
    call_id = "rq-body-#{System.unique_integer([:positive])}"
    service = "http://localhost:#{ctx.upstreams.plain.port}"

    H.create_pipeline!(ctx, "body #{ctx.door} #{ctx.mode}", "/rq-body-#{ctx.door}", %{
      on_receive: [
        H.transform([%{"action" => "json_set", "field" => "token", "value" => SecretVars.ref(@key)}]),
        request_step(ctx, %{
          "method" => "POST",
          "url" => "#{service}/service/body",
          "headers" => [
            %{"name" => "content-type", "value" => "application/json"},
            %{"name" => "x-test-request-id", "value" => call_id}
          ],
          "source" => %{"in" => "request_body"},
          "target" => %{"in" => "vars", "name" => "svc"}
        })
      ],
      on_send: [H.respond(200, "${var.svc}", %{"content_type" => "application/json"})]
    })

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/rq-body-#{ctx.door}/echo",
        headers: [{"content-type", "application/json"}],
        body: Jason.encode!(%{order: 1})
      )

    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"

    assert [_call] = PipelineUpstream.seen(ctx.upstreams, call_id)
    # The service's echo, which the pipeline answers the client with.
    service_echo = Jason.decode!(response.body)
    assert Jason.decode!(service_echo["body"]) == %{"order" => 1, "token" => @secret_value}

    parent = H.recorded!(ctx, response.test_id)
    assert [child] = children(ctx, parent.id)
    refute_request_leak(child)
  end

  # The child's request side: what the proxy sent the service, as recorded.
  # Its response is the service's echo, which holds the value by design.
  defp refute_request_leak(child) do
    request_side =
      Map.reject(child["attributes"], fn {name, _} ->
        String.starts_with?(name, "response") or name == "original_response"
      end)

    leaking =
      for {name, value} <- request_side,
          inspect(value, limit: :infinity, printable_limit: :infinity) =~ @secret_value,
          do: name

    assert leaking == [], "the child exchange records the value in #{inspect(leaking)}"
    SecretVars.refute_leak(request_side, @key, @secret_value, "the child exchange's request")
  end

  defp request_step(ctx, settings) do
    %{"plugin" => "request", "settings" => Map.merge(%{"proxy_user_id" => ctx.caller.id}, settings)}
  end

  # A step's `written` trace records each write with the value written, so a
  # write to a variable repeats that variable's value: drop those as well.
  defp without_vars(%{} = map),
    do:
      map
      |> Map.delete("vars")
      |> Map.new(fn
        {"written", writes} when is_list(writes) -> {"written", writes |> Enum.reject(&var_write?/1) |> without_vars()}
        {k, v} -> {k, without_vars(v)}
      end)

  defp without_vars(list) when is_list(list), do: Enum.map(list, &without_vars/1)
  defp without_vars(other), do: other

  defp var_write?(%{"at" => %{"in" => "vars"}}), do: true
  defp var_write?(_write), do: false

  # Every `calls` list anywhere in the execution summary.
  defp find_calls(%{"calls" => calls} = map), do: [calls | find_calls(Map.delete(map, "calls"))]
  defp find_calls(%{} = map), do: map |> Map.values() |> Enum.flat_map(&find_calls/1)
  defp find_calls(list) when is_list(list), do: Enum.flat_map(list, &find_calls/1)
  defp find_calls(_other), do: []

  defp children(ctx, parent_id) do
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/http-exchanges?parent_exchange_id=#{parent_id}"

    Enum.reduce_while(1..25, [], fn _, _ ->
      case Req.get(url, headers: [{"authorization", "Bearer #{ctx.api_key}"}], retry: false) do
        {:ok, %{status: 200, body: %{"data" => [_ | _] = rows}}} ->
          {:halt, rows}

        _ ->
          Process.sleep(200)
          {:cont, []}
      end
    end)
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {key, value} -> if String.downcase(key) == name, do: value end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
