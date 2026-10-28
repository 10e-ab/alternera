# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineSecretsClientInjectionTest do
  @moduledoc """
  A client cannot reach a tenant secret by writing a reference itself
  (spec 047, T031: FR-020, FR-021, FR-027, V-4, V-5), in every door ×
  evaluation mode × HTTP/1.1, h2c and HTTP/2.

  The proxy resolves `{{secret.NAME}}` only where bytes leave for the
  upstream, and only a reference stamped with this exchange's token
  (`Pipelines.WireSecrets`). A reference a client sends carries no token,
  so it must reach the upstream as the text it was, whichever carrier holds
  it — while a step's own reference, on the same request, still resolves:

    1. In the URL path, the query and a header.
    2. In a request body a body step holds (Transform `json_set`).
    3. With a guessed token (`{{secret.NAME.<22 chars>}}`), in a header
       and in the body.
    4. Split across two body writes (HTTP/1.1 chunks, HTTP/2 DATA frames).
    5. A plain `{{NAME}}` and a `${var.x}` the client sends, copied by a
       Transform from one header to another, are not expanded.
    6. A client body equal to the secret's value is recorded as sent: the
       proxy never matches values (046 FR-010).

  Every case checks that the recorded request side holds neither the value
  nor a token. Variables are `ST047_INJ_*`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secrets_client_injection_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SecretVars

  @moduletag :system_test

  @key "ST047_INJ_KEY"
  @env "ST047_INJ_ENV"
  @secret_value "inj-s3cr3t-#{System.unique_integer([:positive])}"
  @fake_token String.duplicate("A", 22)

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Injection")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    SecretVars.sweep(ctx, "ST047_INJ_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    SecretVars.create!(ctx, @env, "staging", false)

    # The pipeline's own reference on every request: proof that resolution
    # works beside the client's text.
    partner = H.set_header("X-Partner-Token", "Bearer #{SecretVars.ref(@key)}")

    H.create_pipeline!(ctx, "head", "/inj-head", %{on_receive: [partner]})

    H.create_pipeline!(ctx, "body", "/inj-body", %{
      on_receive: [
        partner,
        H.transform([%{"action" => "json_set", "field" => "seen", "value" => "yes"}])
      ]
    })

    H.create_pipeline!(ctx, "copy", "/inj-copy", %{
      on_receive: [
        H.transform([], %{
          "source" => %{"in" => "request_headers", "name" => "X-Client-Template"},
          "target" => %{"in" => "request_headers", "name" => "X-Copied"}
        })
      ]
    })

    {:ok, ctx}
  end

  test "1. a reference in the path, the query and a header goes out as text", ctx do
    reference = SecretVars.ref(@key)
    encoded = URI.encode(reference, &URI.char_unreserved?/1)

    response =
      PipelineMatrix.send!(ctx,
        path: "/inj-head/#{encoded}/echo?ckey=" <> URI.encode_www_form(reference),
        headers: [{"x-client-token", reference}]
      )

    echo = echo!(ctx, response)
    assert echo["headers"]["x-partner-token"] == ["Bearer #{@secret_value}"]
    assert echo["headers"]["x-client-token"] == [reference]
    assert URI.decode_query(echo["query"])["ckey"] == reference
    assert URI.decode(echo["path"]) == "/inj-head/#{reference}/echo"

    refute_recorded_leak(ctx, response)
  end

  test "2. a reference in a body a step holds goes out as text", ctx do
    body =
      Jason.encode!(%{
        note: SecretVars.ref(@key),
        plain: SecretVars.plain_ref(@env),
        var: "${var.x}"
      })

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/inj-body/echo",
        headers: [{"content-type", "application/json"}],
        body: body
      )

    echo = echo!(ctx, response)
    assert echo["headers"]["x-partner-token"] == ["Bearer #{@secret_value}"]

    sent = Jason.decode!(echo["body"])
    assert sent["seen"] == "yes", "the body step did not run: #{echo["body"]}"
    assert sent["note"] == SecretVars.ref(@key)
    assert sent["plain"] == SecretVars.plain_ref(@env)
    assert sent["var"] == "${var.x}"

    refute_recorded_leak(ctx, response)
  end

  test "3. a guessed token resolves nothing", ctx do
    guessed = "{{secret.#{@key}.#{@fake_token}}}"

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/inj-body/echo",
        headers: [{"content-type", "application/json"}, {"x-client-token", guessed}],
        body: Jason.encode!(%{note: guessed})
      )

    echo = echo!(ctx, response)
    assert echo["headers"]["x-client-token"] == [guessed]
    assert Jason.decode!(echo["body"])["note"] == guessed

    refute_recorded_leak(ctx, response)
  end

  test "4. a reference split across two body writes goes out as text", ctx do
    {first, second} = String.split_at(Jason.encode!(%{note: SecretVars.ref(@key)}), 14)

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/inj-body/echo",
        headers: [{"content-type", "application/json"}],
        body: {:chunks, [first, second]},
        chunked: true
      )

    echo = echo!(ctx, response)
    assert Jason.decode!(echo["body"])["note"] == SecretVars.ref(@key)

    refute_recorded_leak(ctx, response)
  end

  test "5. a plain reference and a variable placeholder a step copies are not expanded",
       ctx do
    template = "#{SecretVars.plain_ref(@env)} ${var.x} #{SecretVars.ref(@key)}"

    response =
      PipelineMatrix.send!(ctx,
        path: "/inj-copy/echo",
        headers: [{"x-client-template", template}]
      )

    echo = echo!(ctx, response)
    assert echo["headers"]["x-copied"] == [template]

    refute_recorded_leak(ctx, response)
  end

  test "6. a client body equal to the secret's value is recorded as sent", ctx do
    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/inj-head/echo",
        headers: [{"content-type", "text/plain"}],
        body: @secret_value
      )

    echo = echo!(ctx, response)
    assert echo["body"] == @secret_value

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.request_text_body == @secret_value, "the client's own body was altered on record"
  end

  defp echo!(ctx, response) do
    assert response.error == nil, "#{ctx.label}: #{inspect(response.error)}"
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
    Jason.decode!(response.body)
  end

  # The request side of the recording: the response is the upstream's echo
  # and holds the value by design (a documented limit).
  defp refute_recorded_leak(ctx, response) do
    exchange = H.recorded!(ctx, response.test_id)

    request_side =
      Map.take(exchange, [:url, :forwarded_url, :request_headers, :query_params, :request_text_body, :rewritten_bodies])

    SecretVars.refute_leak(request_side, @key, @secret_value, "the recorded request (#{ctx.label})")
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
