# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineSecretsMetadataTest do
  @moduledoc """
  What the recorded exchange says about the secrets its pipelines wrote
  (`http_exchanges.metadata`, `Proxy.ExchangeMetadata`), and that nothing
  kept of it holds a value or a token, in every door × evaluation mode ×
  HTTP/1.1, h2c and HTTP/2:

    1. One exchange whose pipeline writes the secret into a request
       header, a query parameter and the request body. The upstream gets
       the value in all three; the row names the three parts
       (`request_headers`, `url`, `request_body`, and `variables`, the
       Transform's other write) and its body went through held; the
       request side of the row and the execution row hold the reference,
       never the value or a token.
    2. A secret an On send step writes into the response body reaches the
       client as the reference; the row names `response_body` and holds
       no value and no token anywhere.
    3. A pipeline that writes no secret: the row says none (`metadata` has
       no `secrets`), which is what lets the recorder and test matching
       skip searching it.

  The upstream echoes what it received, so in case 1 its response body
  holds the value: an upstream's own response is recorded as it came, and
  that case checks the request side and the executions.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secrets_metadata_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SecretVars

  @moduletag :system_test

  @key "ST047_MD_KEY"
  @secret_value "md-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 SecretMetadata")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    SecretVars.sweep(ctx, "ST047_MD_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    ref = SecretVars.ref(@key)

    H.create_pipeline!(ctx, "all parts", "/md-all", %{
      on_receive: [
        Map.put(
          %{
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [
                %{"type" => "headers", "set" => %{"X-Md-Key" => "Bearer #{ref}"}},
                %{"type" => "query", "add" => %{"mdkey" => ref}}
              ]
            }
          },
          "id",
          "md-head"
        ),
        Map.put(
          H.transform([%{"action" => "json_set", "field" => "token", "value" => ref}]),
          "id",
          "md-body"
        )
      ]
    })

    H.create_pipeline!(ctx, "response body", "/md-response", %{
      on_send: [H.transform([%{"action" => "json_set", "field" => "token", "value" => ref}])]
    })

    H.create_pipeline!(ctx, "plain", "/md-plain", %{
      on_receive: [H.set_header("X-Md-Plain", "plain")]
    })

    on_exit(fn -> SecretVars.sweep(ctx, "ST047_MD_") end)
    {:ok, ctx}
  end

  defp echo!(ctx, response) do
    assert response.status == 200,
           "#{ctx.label}: status #{inspect(response.status)} error #{inspect(response.error)} body #{inspect(response.body)}"

    Jason.decode!(response.body)
  end

  defp facts(exchange), do: exchange.metadata || %{}

  # The request side of a row: what the proxy kept of the request it sent.
  @request_side ~w(url forwarded_url forwarded_host request_headers query_params
                   request_text_body request_binary_body rewritten_bodies original_request
                   metadata)a

  test "1. a secret in a header, the query and the request body of one exchange", ctx do
    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/md-all/echo?page=1",
        headers: [{"content-type", "application/json"}],
        body: Jason.encode!(%{order: 7})
      )

    echo = echo!(ctx, response)
    assert echo["headers"]["x-md-key"] == ["Bearer #{@secret_value}"]
    assert URI.decode_query(echo["query"])["mdkey"] == @secret_value
    assert Jason.decode!(echo["body"]) == %{"order" => 7, "token" => @secret_value}

    exchange = H.recorded!(ctx, response.test_id)

    assert Enum.sort(facts(exchange)["secrets"] || []) ==
             ~w(request_body request_headers url variables),
           "#{ctx.label}: metadata #{inspect(facts(exchange))}"

    assert "request_held" in (facts(exchange)["body"] || []),
           "#{ctx.label}: metadata #{inspect(facts(exchange))}"

    recorded = Map.take(exchange, @request_side)
    SecretVars.refute_leak(recorded, @key, @secret_value, "the recorded request (#{ctx.label})")

    assert SecretVars.header(exchange.request_headers, "x-md-key") == "Bearer #{SecretVars.ref(@key)}"

    for execution <- H.executions!(ctx, response.test_id) do
      SecretVars.refute_leak(execution, @key, @secret_value, "an execution row (#{ctx.label})")
    end
  end

  test "2. a secret written into the response body reaches the client as the reference", ctx do
    response = PipelineMatrix.send!(ctx, path: "/md-response/echo")

    echo = echo!(ctx, response)
    assert echo["token"] == SecretVars.ref(@key), "#{ctx.label}: client got #{inspect(echo["token"])}"
    SecretVars.refute_leak(response.body, @key, @secret_value, "the client's response (#{ctx.label})")

    exchange = H.recorded!(ctx, response.test_id)

    assert "response_body" in (facts(exchange)["secrets"] || []),
           "#{ctx.label}: metadata #{inspect(facts(exchange))}"

    SecretVars.refute_leak(exchange, @key, @secret_value, "the recorded exchange (#{ctx.label})")

    for execution <- H.executions!(ctx, response.test_id) do
      SecretVars.refute_leak(execution, @key, @secret_value, "an execution row (#{ctx.label})")
    end
  end

  test "3. a pipeline that writes no secret records none", ctx do
    response = PipelineMatrix.send!(ctx, path: "/md-plain/echo")

    echo = echo!(ctx, response)
    assert echo["headers"]["x-md-plain"] == ["plain"]

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.pipelines_applied
    refute Map.has_key?(facts(exchange), "secrets"), "#{ctx.label}: metadata #{inspect(facts(exchange))}"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
