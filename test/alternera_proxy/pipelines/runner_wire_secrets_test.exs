defmodule AlterneraProxy.Pipelines.RunnerWireSecretsTest do
  @moduledoc """
  A secret reference a step writes toward the client goes as the setting
  writes it, `{{secret.NAME}}`, never stamped with the exchange's token
  (`Pipelines.WireSecrets`): an answer in any phase, On error's included,
  a held response body (`Runner.run_body/6`) and a response header value
  (`Streaming.ResponsePipelineTransforms`). The request side keeps the
  stamp, which the upstream write resolves.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Proxy.Streaming.ResponsePipelineTransforms

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant, token: WireSecrets.new_token()}
  end

  defp pipeline(tenant, sections) do
    Map.merge(
      %{id: "p", name: "secrets", tenant_id: tenant.id},
      Runner.prepare(sections, %{
        tenant_id: tenant.id,
        pipeline_id: "p",
        pipeline_name: "secrets"
      })
    )
  end

  defp request(tenant, token),
    do: %{
      method: "POST",
      url: "http://api.example.com/x",
      path: "/x",
      query_string: "",
      host: "api.example.com",
      headers: %{"x-in" => "x"},
      tenant_id: tenant.id,
      secret_token: token
    }

  defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

  # A Transform that puts the reference in the variable `tok`.
  defp to_var(direction) do
    step("transform", %{
      "direction" => direction,
      "source" => %{"in" => "#{direction}_headers", "name" => "X-In"},
      "target" => %{"in" => "vars", "name" => "tok"},
      "actions" => [%{"action" => "replace", "value" => "{{secret.TOKEN}}"}]
    })
  end

  defp respond, do: step("respond", %{"status" => 200, "body" => "got ${var.tok}"})

  defp json_set(direction) do
    step("transform", %{
      "direction" => direction,
      "actions" => [%{"action" => "json_set", "field" => "token", "value" => "{{secret.TOKEN}}"}]
    })
  end

  defp refute_token(text, token) do
    refute text =~ token
    refute text =~ "s3cr3t"
  end

  describe "an answer" do
    test "a request-phase Respond answers the reference; the variable keeps the stamp", %{
      tenant: tenant,
      token: token
    } do
      p = pipeline(tenant, %{on_receive: [to_var("request"), respond()]})

      %Result{status: :respond, answer: answer, exchange: exchange} =
        Runner.run_request(p, request(tenant, token))

      assert answer.body == "got {{secret.TOKEN}}"
      assert exchange.vars["tok"] == WireSecrets.stamp("TOKEN", token)
    end

    test "a response-phase Respond answers the reference", %{tenant: tenant, token: token} do
      p = pipeline(tenant, %{on_send: [to_var("response"), respond()]})
      response = %{status: 200, headers: %{"x-in" => "x"}, body: ""}

      %Result{status: :respond, answer: answer, exchange: exchange} =
        Runner.run_response([p], response, Runner.exchange(request(tenant, token)))

      assert answer.body == "got {{secret.TOKEN}}"
      assert Runner.stop(exchange).answer.body == "got {{secret.TOKEN}}"
    end

    test "On error's answer carries the reference", %{tenant: tenant, token: token} do
      p =
        pipeline(tenant, %{
          on_send: [
            to_var("response"),
            step("fail", %{"type" => "rejected", "message" => "no"})
          ],
          on_error: [step("respond", %{"status" => 500, "body" => "err ${var.tok}"})]
        })

      response = %{status: 200, headers: %{"x-in" => "x"}, body: ""}

      %Result{status: :respond, answer: answer} =
        Runner.run_response([p], response, Runner.exchange(request(tenant, token)))

      assert answer.body == "err {{secret.TOKEN}}"
    end

    test "an upstream failure's On error answer carries the reference", %{
      tenant: tenant,
      token: token
    } do
      p =
        pipeline(tenant, %{
          on_receive: [to_var("request")],
          on_error: [step("respond", %{"status" => 503, "body" => "down ${var.tok}"})]
        })

      %Result{exchange: exchange} = Runner.run_request(p, request(tenant, token))

      assert {:respond, answer, _handled} =
               Runner.upstream_failure([p], "connection", "refused", 502, exchange)

      assert answer.body == "down {{secret.TOKEN}}"
    end
  end

  describe "a held body" do
    test "a response body carries the reference; a request body keeps the stamp", %{
      tenant: tenant,
      token: token
    } do
      exchange = Runner.exchange(request(tenant, token))

      response =
        Runner.run_body(
          [pipeline(tenant, %{on_send: [json_set("response")]})],
          :response_body,
          ~s({"id":1}),
          "application/json",
          exchange
        )

      assert Jason.decode!(response.body)["token"] == "{{secret.TOKEN}}"
      refute_token(response.body, token)

      request =
        Runner.run_body(
          [pipeline(tenant, %{on_receive: [json_set("request")]})],
          :request_body,
          ~s({"id":1}),
          "application/json",
          exchange
        )

      assert Jason.decode!(request.body)["token"] == WireSecrets.stamp("TOKEN", token)
    end

    test "a handle comes back a handle, unstamped", %{tenant: tenant, token: token} do
      result =
        Runner.run_body(
          [pipeline(tenant, %{on_send: [json_set("response")]})],
          :response_body,
          {:inline, ~s({"id":1})},
          "application/json",
          Runner.exchange(request(tenant, token))
        )

      assert {:inline, body} = result.body
      assert Jason.decode!(body)["token"] == "{{secret.TOKEN}}"
    end
  end

  describe "a response head" do
    test "a value a step wrote carries the reference; the upstream's own go as they came", %{
      tenant: tenant,
      token: token
    } do
      upstream = "{{secret.TOKEN.#{String.duplicate("A", 22)}}}"

      p =
        pipeline(tenant, %{
          on_send: [
            step("transform", %{
              "direction" => "response",
              "source" => %{"in" => "response_headers", "name" => "X-In"},
              "target" => %{"in" => "response_headers", "name" => "X-Transform"},
              "actions" => [%{"action" => "replace", "value" => "{{secret.TOKEN}}"}]
            }),
            step("script", %{
              "direction" => "response",
              "source" => ~s|return "Bearer " .. tenant.secret("TOKEN")|,
              "target" => %{"in" => "response_headers", "name" => "X-Script"}
            })
          ]
        })

      headers = [{"X-In", "x"}, {"X-Upstream", upstream}]

      {sent, _outcomes, exchange} =
        ResponsePipelineTransforms.apply_recorded(
          headers,
          [p],
          Runner.exchange(request(tenant, token)),
          200
        )

      assert {"x-transform", "{{secret.TOKEN}}"} in sent
      assert {"x-script", "Bearer {{secret.TOKEN}}"} in sent
      assert {"X-Upstream", upstream} in sent
      refute_token(inspect(sent), token)

      # The response body phase still reads what the steps wrote.
      written =
        Enum.find_value(exchange.response.headers, fn {name, value} ->
          if String.downcase(name) == "x-transform", do: value
        end)

      assert written == WireSecrets.stamp("TOKEN", token)
    end
  end
end
