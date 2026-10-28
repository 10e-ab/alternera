# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineSecretsResponseTest do
  @moduledoc """
  A secret reference a step writes toward the client goes out as the
  reference, never the value and never stamped with the exchange's token
  (spec 047, T040: FR-024, V-13; decision D-1, fixed by PR #252), in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. An On send Transform `json_set` writes `{{secret.KEY}}` into the
       response body.
    2. An On send Script writes `tenant.secret("KEY")` into a response
       header.
    3. A Respond answers with `${var.ref}`, a variable an On receive Script
       set to `tenant.secret("KEY")`.

  Each checks what the client received and that the recorded response
  holds no value and no token.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secrets_response_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SecretVars

  @moduletag :system_test

  @key "ST047_RS_KEY"
  @secret_value "rs-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ResponseSecrets")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    SecretVars.sweep(ctx, "ST047_RS_")
    SecretVars.create!(ctx, @key, @secret_value, true)

    H.create_pipeline!(ctx, "body", "/rs-body", %{
      on_send: [
        H.transform([%{"action" => "json_set", "field" => "leak", "value" => SecretVars.ref(@key)}])
      ]
    })

    H.create_pipeline!(ctx, "header", "/rs-header", %{
      on_send: [
        H.script(~s{return tenant.secret("#{@key}")}, %{
          "target" => %{"in" => "response_headers", "name" => "X-Leak"}
        })
      ]
    })

    H.create_pipeline!(ctx, "respond", "/rs-respond", %{
      on_receive: [
        H.script(~s{return tenant.secret("#{@key}")}, %{"target" => %{"in" => "vars", "name" => "ref"}}),
        H.respond(200, "${var.ref}")
      ]
    })

    {:ok, ctx}
  end

  test "1. an On send Transform writing a secret into the response body", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rs-body/echo")
    assert_ok(ctx, response)

    assert Jason.decode!(response.body)["leak"] == SecretVars.ref(@key)
    assert_clean(ctx, response)
  end

  test "2. an On send Script writing a secret into a response header", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rs-header/echo")
    assert_ok(ctx, response)

    assert PipelineClient.header(response, "x-leak") == SecretVars.ref(@key)
    assert_clean(ctx, response)
  end

  test "3. a Respond answering with a variable that holds a secret reference", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rs-respond/echo")
    assert_ok(ctx, response)

    assert response.body == SecretVars.ref(@key)
    assert_clean(ctx, response)
  end

  defp assert_ok(ctx, response) do
    assert response.error == nil, "#{ctx.label}: #{inspect(response.error)}"
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
  end

  # Neither what the client got nor what was recorded holds the value or a token.
  defp assert_clean(ctx, response) do
    SecretVars.refute_leak(
      %{headers: response.headers, body: response.body},
      @key,
      @secret_value,
      "the response to the client (#{ctx.label})"
    )

    exchange = H.recorded!(ctx, response.test_id)

    recorded =
      Map.take(exchange, [
        :response_headers,
        :response_text_body,
        :original_response,
        :rewritten_bodies
      ])

    SecretVars.refute_leak(recorded, @key, @secret_value, "the recorded response (#{ctx.label})")
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
