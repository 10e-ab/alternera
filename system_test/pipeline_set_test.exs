# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineSetTest do
  @moduledoc """
  The Set plugin through the live proxy (`docs/SET_PLUGIN_DESIGN.md`), in
  every door × evaluation mode × HTTP/1.1, h2c and HTTP/2, with the
  tenant's body transformations on:

    1. Head rows in order: a hard-coded header, a variable from a header
       with a default, a header from that variable, and the query from a
       header. Without the header the query row has nothing to read and no
       If missing, so the step fails `missing_value` with none of its rows
       written, and a step stored without an On failure fails the request.
    2. A body row and a header row in one step: the step runs in the body
       phase and both reach the upstream.
    3. On send: a response header from a request header and a JSON value
       into the response body.
    4. A header copied to a variable is recorded redacted as that header.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_set_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @token "partner-s3cret-token"

  defp set(values, extra \\ %{}),
    do: Map.merge(%{"plugin" => "set", "settings" => %{"values" => values}}, extra)

  defp header(name), do: %{"in" => "request_headers", "name" => name}

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "Set plugin")

    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: previous}) end)

    H.create_pipeline!(ctx, "head rows", "/set-head", %{
      on_receive: [
        set([
          %{"to" => header("X-Env"), "value" => "staging"},
          %{"to" => %{"in" => "vars", "name" => "id"}, "from" => header("X-User-Id"), "default" => "anonymous"},
          %{"to" => header("X-Id"), "value" => "id-${var.id}"},
          %{"to" => %{"in" => "query", "name" => "user"}, "from" => header("X-User-Id")}
        ])
      ]
    })

    H.create_pipeline!(ctx, "body and head", "/set-body", %{
      on_receive: [
        set([
          %{"to" => %{"in" => "request_body", "path" => "user.id"}, "from" => header("X-User-Id")},
          %{"to" => header("X-Set"), "value" => "yes"}
        ])
      ]
    })

    H.create_pipeline!(ctx, "on send", "/set-response", %{
      on_send: [
        set([
          %{"to" => %{"in" => "response_headers", "name" => "X-Echo-Req"}, "from" => header("X-Req")},
          %{"to" => %{"in" => "response_body", "path" => "added"}, "value" => %{"n" => 1}}
        ])
      ]
    })

    H.create_pipeline!(ctx, "marked", "/set-mark", %{
      on_receive: [
        set([%{"to" => %{"in" => "vars", "name" => "token"}, "from" => header("X-Partner-Token")}], %{
          "id" => "copy"
        })
      ]
    })

    {:ok, ctx}
  end

  defp echo!(ctx, opts) do
    response = PipelineMatrix.send!(ctx, opts)
    assert response.status == 200, "#{ctx.label} #{opts[:path]}: #{response.status} #{inspect(response.error)} #{response.body}"
    {response, Jason.decode!(response.body)}
  end

  test "1. head rows run in order; a row with nothing to read and no If missing fails the step", ctx do
    {_response, echo} = echo!(ctx, path: "/set-head/echo", headers: [{"x-user-id", "u-42"}])
    assert echo["headers"]["x-env"] == ["staging"]
    assert echo["headers"]["x-id"] == ["id-u-42"]
    assert URI.decode_query(echo["query"] || "")["user"] == "u-42"

    # The query row reads the header with no If missing (the variable row has
    # one): the step fails `missing_value`, none of its rows take effect, and
    # the step is stored without an On failure, so the request fails.
    response = PipelineMatrix.send!(ctx, path: "/set-head/echo")
    assert response.status == 502, "#{ctx.label} /set-head/echo: #{response.status} #{inspect(response.error)} #{response.body}"
    assert response.body =~ "missing_value"
  end

  test "2. a body row and a header row in one step both reach the upstream", ctx do
    {_response, echo} =
      echo!(ctx,
        method: "POST",
        path: "/set-body/echo",
        headers: [{"content-type", "application/json"}, {"x-user-id", "u-7"}],
        body: ~s({"user":{"name":"Ada"}})
      )

    assert Jason.decode!(echo["body"])["user"] == %{"name" => "Ada", "id" => "u-7"}
    assert echo["headers"]["x-set"] == ["yes"]
  end

  test "3. On send sets a response header and a field in the response body", ctx do
    {response, echo} = echo!(ctx, path: "/set-response/echo", headers: [{"x-req", "from-request"}])
    assert PipelineClient.header(response, "x-echo-req") == "from-request"
    assert echo["added"] == %{"n" => 1}
  end

  test "4. a header copied to a variable is recorded redacted as that header", ctx do
    tenant = SystemTestHelper.get_system_test_tenant()
    original = Map.take(tenant, [:redaction_enabled, :redact_headers])

    {:ok, _} =
      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: true,
        redact_headers: ["x-partner-token" | tenant.redact_headers || []]
      })

    on_exit(fn ->
      SystemTestHelper.update_tenant_redaction_settings(SystemTestHelper.get_system_test_tenant(), %{
        redaction_enabled: original.redaction_enabled || false,
        redact_headers: original.redact_headers || []
      })
    end)

    {response, _echo} = echo!(ctx, path: "/set-mark/echo", headers: [{"x-partner-token", @token}])

    execution = H.execution!(ctx, response.test_id)
    step = H.assert_outcome(execution, "copy", "applied")
    assert is_binary(step["vars"]["token"]), "#{ctx.label}: no recorded token variable in #{inspect(step)}"

    recorded = inspect(execution, printable_limit: :infinity)
    refute recorded =~ @token, "#{ctx.label}: the token was recorded in #{recorded}"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
