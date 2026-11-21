# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineVariablesLifecycleTest do
  @moduledoc """
  Tenant variables over their life, and where each kind may go (spec 047,
  T035: V-8, V-9, V-10, V-20, V-22, FR-026, FR-028), in every door ×
  evaluation mode over HTTP/1.1:

    1. A reference whose kind disagrees with the variable (a plain reference
       to a secret, a secret reference to a plain variable) is refused at
       save.
    2. A variable whose kind is flipped after the pipeline was saved fails
       the next exchange closed.
    3. `{{NAME}}` in a pipeline's match condition, a choice branch and a
       catch compares against the value; an undefined name compares as the
       literal text.
    4. A secret rotated through the API: the next exchange sends the new
       value.
    5. Export and import keep the references; importing while the variable
       does not exist warns, the step fails until it is created again.
    6. A secret is refused at save in a Respond, a Fail, a condition and a
       response-side Rewrite; a Rewrite in On error that runs in the
       response phase fails at run time, sending no value and no token.
    7. An exchange variable set on receive is read on send; a variable name
       outside the pattern is refused at save.

  Licensing of new references (046 FR-014, V-21) needs a licence toggle on
  the target and stays covered by `validate_tenant_vars_test.exs`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_variables_lifecycle_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.PipelineUpstream
  alias AlterneraProxy.SystemTest.SecretVars

  @moduletag :system_test

  @prefix "ST047_LC_"
  @key @prefix <> "KEY"
  @env @prefix <> "ENV"
  @secret_value "lc-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 VarLifecycle")
    SecretVars.sweep(ctx, @prefix)
    SecretVars.create!(ctx, @key, @secret_value, true)
    SecretVars.create!(ctx, @env, "staging", false)
    {:ok, ctx}
  end

  test "1. a reference of the wrong kind is refused at save", ctx do
    assert_refused(
      save(ctx, "wrong plain", [H.set_header("X-A", SecretVars.plain_ref(@key))]),
      ~r/is a secret variable/
    )

    assert_refused(save(ctx, "wrong secret", [H.set_header("X-A", SecretVars.ref(@env))]), ~r/secret|plain/)
  end

  test "2. a variable flipped to the other kind after save fails closed", ctx do
    name = @prefix <> "FLIP_" <> mode_suffix(ctx)
    id = SecretVars.create!(ctx, name, "flip-#{System.unique_integer([:positive])}", true)
    path = "/lc-flip-#{ctx.mode}"
    H.create_pipeline!(ctx, "flip #{ctx.mode}", path, %{on_receive: [H.set_header("X-F", SecretVars.ref(name))]})

    assert PipelineMatrix.send!(ctx, path: path <> "/echo").status == 200

    SecretVars.update!(ctx, id, %{is_secret: false, value: "now-plain"})
    H.propagate(ctx)

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")
    assert response.status == 500, "#{ctx.label}: #{response.status} #{response.body}"
    assert PipelineUpstream.seen(ctx.upstreams, response.test_id) == []
  end

  test "3. a plain variable in conditions compares against its value", ctx do
    path = "/lc-cond-#{ctx.mode}"
    env_header = %{"type" => "header", "name" => "x-env", "operator" => "equals", "value" => SecretVars.plain_ref(@env)}
    undefined = %{"type" => "header", "name" => "x-undef", "operator" => "equals", "value" => "{{#{@prefix}UNDEFINED}}"}

    H.create_pipeline!(ctx, "cond #{ctx.mode}", path, %{
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => path}],
      on_receive: [
        H.choice([{[env_header], [H.set_header("X-Branch", "env")]}, {[undefined], [H.set_header("X-Branch", "literal")]}], [
          H.set_header("X-Branch", "otherwise")
        ]),
        H.try_catch([H.fail("probe", "boom")], [
          %{"errors" => ["probe"], "when" => [env_header], "steps" => [H.set_header("X-Caught", "env")], "then" => "continue"},
          %{"errors" => ["*"], "steps" => [H.set_header("X-Caught", "other")], "then" => "continue"}
        ])
      ]
    })

    staging = echo!(ctx, PipelineMatrix.send!(ctx, path: path <> "/echo", headers: [{"x-env", "staging"}]))
    assert staging["headers"]["x-branch"] == ["env"]
    assert staging["headers"]["x-caught"] == ["env"]

    written = echo!(ctx, PipelineMatrix.send!(ctx, path: path <> "/echo", headers: [{"x-env", SecretVars.plain_ref(@env)}]))
    assert written["headers"]["x-branch"] == ["otherwise"], "the reference text itself must not match"
    assert written["headers"]["x-caught"] == ["other"]

    literal =
      echo!(ctx, PipelineMatrix.send!(ctx, path: path <> "/echo", headers: [{"x-undef", "{{#{@prefix}UNDEFINED}}"}]))

    assert literal["headers"]["x-branch"] == ["literal"]
  end

  test "4. a rotated secret is sent with its new value", ctx do
    name = @prefix <> "ROTATE_" <> mode_suffix(ctx)
    id = SecretVars.create!(ctx, name, "before-#{System.unique_integer([:positive])}", true)
    path = "/lc-rotate-#{ctx.mode}"
    H.create_pipeline!(ctx, "rotate #{ctx.mode}", path, %{on_receive: [H.set_header("X-R", SecretVars.ref(name))]})

    before = echo!(ctx, PipelineMatrix.send!(ctx, path: path <> "/echo"))
    assert [<<"before-", _::binary>>] = before["headers"]["x-r"]

    after_value = "after-#{System.unique_integer([:positive])}"
    SecretVars.update!(ctx, id, %{value: after_value})

    rotated = echo!(ctx, PipelineMatrix.send!(ctx, path: path <> "/echo"))
    assert rotated["headers"]["x-r"] == [after_value]
  end

  test "5. export and import keep the references and warn about a missing variable", ctx do
    name = @prefix <> "EXPORT_" <> mode_suffix(ctx)
    value = "exp-#{System.unique_integer([:positive])}"
    var_id = SecretVars.create!(ctx, name, value, true)
    path = "/lc-export-#{ctx.mode}"
    pipeline_name = "export #{ctx.door} #{ctx.mode}"
    id = H.create_pipeline!(ctx, pipeline_name, path, %{on_receive: [H.set_header("X-E", SecretVars.ref(name))]})

    yaml = api!(ctx, :get, "/pipelines/#{id}/export").body
    assert yaml =~ SecretVars.ref(name)
    refute yaml =~ value

    # Gone from the tenant: the pipeline and the variable it needs.
    {:ok, %{status: status}} = Req.delete("#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines/#{id}", headers: auth(ctx))
    assert status in [200, 204]
    :ok = SecretVars.delete(ctx, var_id)

    validated = api!(ctx, :post, "/import/validate", json: %{data: yaml}).body
    assert inspect(validated) =~ name, "the import should warn about #{name}: #{inspect(validated)}"

    applied = api!(ctx, :post, "/import/apply", json: %{data: yaml})
    assert applied.status == 200, inspect(applied.body)
    H.propagate(ctx)

    failing = PipelineMatrix.send!(ctx, path: path <> "/echo")
    assert failing.status == 500, "#{ctx.label}: #{failing.status} #{failing.body}"

    SecretVars.create!(ctx, name, value, true)
    H.propagate(ctx)
    restored = echo!(ctx, PipelineMatrix.send!(ctx, path: path <> "/echo"))
    assert restored["headers"]["x-e"] == [value]
  end

  test "6. a secret is refused where only plain references go", ctx do
    secret = SecretVars.ref(@key)

    assert_refused(save(ctx, "in respond", [H.respond(200, secret)]), ~r/secret reference/)
    assert_refused(save(ctx, "in fail", [H.fail("x", secret)]), ~r/secret reference/)

    assert_refused(
      save(ctx, "in condition", [], %{
        conditions: [%{"type" => "header", "name" => "x-a", "operator" => "equals", "value" => secret}]
      }),
      ~r/secret/
    )

    assert_refused(
      save(ctx, "in response rewrite", [], %{after: [H.set_header("X-A", secret)]}),
      ~r/secret reference/
    )
  end

  test "6b. an On error Rewrite with a secret in the response phase fails, sending nothing of it",
       ctx do
    path = "/lc-onerror-#{ctx.mode}"

    H.create_pipeline!(ctx, "on error #{ctx.mode}", path, %{
      on_send: [H.fail("late", "after the response")],
      on_error: [H.set_header("X-Leak", SecretVars.ref(@key)), H.respond(503, "handled")]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")
    assert response.status in [500, 503], "#{ctx.label}: #{response.status} #{response.body}"
    assert PipelineClient.header(response, "x-leak") in [nil, SecretVars.ref(@key)]

    SecretVars.refute_leak(%{headers: response.headers, body: response.body}, @key, @secret_value, "the response")

    exchange = H.recorded!(ctx, response.test_id)
    SecretVars.refute_leak(exchange, @key, @secret_value, "the recording")
  end

  test "7. an exchange variable crosses from receive to send; a bad name is refused", ctx do
    path = "/lc-vars-#{ctx.mode}"

    H.create_pipeline!(ctx, "vars #{ctx.mode}", path, %{
      on_receive: [H.script(~s{return "carried"}, %{"target" => %{"in" => "vars", "name" => "note"}})],
      on_send: [H.set_header("X-Note", "${var.note}")]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")
    assert response.status == 200
    assert PipelineClient.header(response, "x-note") == "carried"

    bad = H.script(~s{return "x"}, %{"target" => %{"in" => "vars", "name" => "bad-name"}})
    assert_refused(save(ctx, "bad var", [bad]), ~r/variable name/)
  end

  ## helpers

  # The JSON:API refuses an invalid pipeline with 400 and the reason in each
  # error's detail.
  defp assert_refused({status, body}, reason) do
    assert status in [400, 422], "expected a refusal, got #{status}: #{inspect(body)}"
    details = body |> Map.get("errors", []) |> Enum.map_join("\n", &(&1["detail"] || ""))
    assert details =~ reason, "refused for another reason: #{details}"
  end

  defp mode_suffix(ctx), do: "#{ctx.door}_#{ctx.mode}" |> String.upcase()

  defp echo!(ctx, response) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
    Jason.decode!(response.body)
  end

  # POSTs a pipeline without asserting success; returns {status, body}.
  defp save(ctx, name, before, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          name: "#{ctx.prefix} refused #{name} #{System.unique_integer([:positive])}",
          enabled: true,
          host_pattern: ctx.host_pattern,
          priority: 1,
          tenant_id: ctx.tenant.id,
          conditions: [],
          before: before,
          implementation: [H.upstream_step()]
        },
        extra
      )

    {:ok, %{status: status, body: body}} =
      Req.post("#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines",
        body: Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}}),
        headers: auth(ctx) ++ [{"content-type", "application/vnd.api+json"}],
        retry: false
      )

    {status, body}
  end

  defp api!(ctx, method, path, opts \\ []) do
    {:ok, response} =
      Req.request([method: method, url: "#{H.api_base()}/tenants/#{ctx.tenant.id}#{path}", headers: auth(ctx), retry: false] ++ opts)

    response
  end

  defp auth(ctx), do: [{"authorization", "Bearer #{ctx.api_key}"}]
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
