defmodule Alternera.Testing.TestExecutorCredentialRedactionTest do
  @moduledoc """
  An auth-profile token fetch goes through the proxy marked
  `auth_info.redact_credentials`: its form body holds the client secret and
  its response the access token. No test matches that request
  (`TestMatcher`'s "A request that carries credentials"). Behind that, an
  execution evaluated for a marked request (a spy the codec scores on its
  own, a test handed one directly) holds nothing taken from the request
  body, a credential header or the response body: only what is stored and
  logged changes.
  """

  # async: false — sets the global Logger level of `TestExecutor` and flushes
  # the shared `TestExecutionBuffer`.

  use Alternera.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Alternera.TestHelpers

  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Streaming.{H1PoolForwarder, SpyInjection}

  alias Alternera.Testing.{
    ExecutionRedaction,
    Test,
    TestExecutor,
    TestMatcher
  }

  alias Alternera.TrafficRepo

  @moduletag :use_traffic_repo

  @secret "s3cr3t-fixture"
  @request_body "grant_type=client_credentials&client_id=fixture&client_secret=#{@secret}"
  @basic "Basic b4s1c-fixture"
  @token "t0k3n-fixture"
  @response_body ~s({"access_token":"#{@token}","token_type":"Bearer","expires_in":3600})
  @marker "[redacted: the request carries credentials]"

  setup do
    {:ok, tenant_id: Ecto.UUID.generate(), test_id: Ecto.UUID.generate()}
  end

  defp token_request(opts) do
    request = %{
      method: "POST",
      url: "https://idp.example.com:443/oauth/token",
      host: "idp.example.com",
      path: "/oauth/token",
      query_string: "",
      query_params: %{},
      scheme: "https",
      port: 443,
      client_ip: "127.0.0.1",
      headers: %{
        "content-type" => "application/x-www-form-urlencoded",
        "authorization" => @basic
      },
      body: @request_body
    }

    if Keyword.fetch!(opts, :marked) do
      # The shape `Authenticator` hands the codecs for an internal token.
      Map.put(request, :auth_info, %{method: "internal", redact_credentials: true})
    else
      Map.put(request, :auth_info, %{method: "internal", redact_credentials: false})
    end
  end

  defp mock_asserting_on_body(test_id) do
    %{
      id: test_id,
      name: "POST /oauth/token",
      type: :mock,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"access_token":"mocked"}),
      assertions: %{
        "request" => %{
          "combinator" => "and",
          "enabled" => true,
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "token-body",
              "type" => "request_body",
              "operator" => "equals",
              "enabled" => true,
              "value" => "grant_type=password"
            }
          ]
        }
      }
    }
  end

  defp spy_asserting_on_response(test_id) do
    %{
      id: test_id,
      name: "spy POST /oauth/token",
      type: :spy,
      environment_id: nil,
      assertions: %{
        "combinator" => "and",
        "enabled" => true,
        "not" => false,
        "groups" => [],
        "assertions" => [
          # Passes: a passing body assertion reports the body as `actual`.
          %{
            "id" => "body-contains",
            "type" => "response_body",
            "operator" => "contains",
            "enabled" => true,
            "value" => "access_token"
          },
          # Fails with the body as `actual`.
          %{
            "id" => "body-equals",
            "type" => "response_body",
            "operator" => "equals",
            "enabled" => true,
            "value" => "{}"
          },
          # Fails with the extracted token inside the reason text.
          %{
            "id" => "body-path",
            "type" => "response_body",
            "operator" => "json_path_equals",
            "enabled" => true,
            "path" => "$.access_token",
            "value" => "another-token"
          }
        ],
        "request" => %{
          "combinator" => "and",
          "enabled" => true,
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "req-body",
              "type" => "request_body",
              "operator" => "equals",
              "enabled" => true,
              "value" => "grant_type=password"
            }
          ]
        }
      }
    }
  end

  @response_head [{":status", "200"}, {"content-type", "application/json"}]

  # `config :logger, level: :none` in the test env means a log line is never
  # built; raise the executor's level so the lines under test exist.
  defp with_executor_logs(fun) do
    Logger.put_module_level(TestExecutor, :debug)

    try do
      log = capture_log(fn -> send(self(), {:ran, fun.()}) end)

      receive do
        {:ran, result} -> {result, log}
      after
        0 -> flunk("the function under test did not return")
      end
    after
      Logger.delete_module_level(TestExecutor)
    end
  end

  defp stored(test_id) do
    from(e in "test_executions",
      where: e.test_id == type(^test_id, :binary_id),
      select: %{
        execution_type: e.execution_type,
        execution_result: e.execution_result,
        failure_reason: e.failure_reason,
        matched_conditions: e.matched_conditions,
        assertion_results: e.assertion_results,
        request_snapshot: e.request_snapshot,
        response_snapshot: e.response_snapshot,
        variables_used: e.variables_used
      }
    )
    |> TrafficRepo.one()
  end

  # Everything the row holds, untruncated, for "the secret is nowhere" checks.
  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  defp assertions_by_id(%{"assertions" => assertions} = node) do
    nested = node |> Map.get("groups", []) |> Enum.flat_map(&Map.to_list(assertions_by_id(&1)))
    Map.new(Enum.map(assertions, &{&1["assertion_id"], &1}) ++ nested)
  end

  # The codec side of a spy: evaluate against the response, stash the result,
  # and hand the recorder the `spy_test_info` it writes the execution from.
  defp record_spy(spy_info, tenant_id) do
    {status, results} = SpyInjection.evaluate(spy_info, @response_head, 1_000, @response_body)

    spy_test_info =
      %{spy_result: nil}
      |> H1PoolForwarder.stash_spy_result(spy_info, status, results)
      |> H1PoolForwarder.build_spy_test_info()

    execution_id =
      HttpExchangeRecorder.create_test_execution_from_result(%{
        test_executed: true,
        spy_test_info: spy_test_info,
        headers: %{},
        exchange_id: Ecto.UUID.generate(),
        tenant_id: tenant_id
      })

    assert execution_id, "the spy execution must be recorded"

    {status, results}
  end

  describe "a mock with a failing request-body assertion" do
    test "stores neither the body nor the actual value of a marked request", ctx do
      {result, log} =
        with_executor_logs(fn ->
          TestExecutor.execute_mock(
            mock_asserting_on_body(ctx.test_id),
            token_request(marked: true),
            ctx.tenant_id
          )
        end)

      assert {:ok, response} = result
      assert response.metadata.assertion_failed
      assert response.metadata.test_execution_id

      row = stored(ctx.test_id)

      assert row.request_snapshot["body"] == nil
      assert row.request_snapshot["body_redacted"] == true
      assert row.request_snapshot["body_truncated"] == false
      # What identifies the request stays.
      assert row.request_snapshot["method"] == "POST"
      assert row.request_snapshot["path"] == "/oauth/token"

      results = assertions_by_id(row.assertion_results)

      # The failing assertion keeps its identity and its verdict.
      failed = results["token-body"]
      assert failed["assertion_type"] == "request_body"
      assert failed["operator"] == "equals"
      assert failed["passed"] == false
      assert failed["expected"] == "grant_type=password"
      assert failed["actual"] == @marker
      assert is_binary(failed["reason"]) and failed["reason"] != ""

      assert row.assertion_results["failed_count"] == 1
      assert row.execution_result == "failure"

      refute dump(row) =~ @secret
      refute dump(row) =~ @request_body
      # What the executor hands the codec carries no value either.
      refute dump(response.metadata) =~ @secret

      assert log =~ "serving the mock anyway", "the failure is still logged"
      refute log =~ @secret
    end

    test "still stores the body and the actual value of an unmarked request", ctx do
      assert {:ok, response} =
               TestExecutor.execute_mock(
                 mock_asserting_on_body(ctx.test_id),
                 token_request(marked: false),
                 ctx.tenant_id
               )

      assert response.metadata.assertion_failed

      row = stored(ctx.test_id)

      assert row.request_snapshot["body"] == @request_body
      refute row.request_snapshot["body_redacted"]

      failed = assertions_by_id(row.assertion_results)["token-body"]
      assert failed["actual"] == @request_body
      assert failed["reason"] =~ "does not match expected value"
    end
  end

  describe "a spy with response-body assertions" do
    test "stores no part of a marked request's response body", ctx do
      request = token_request(marked: true)

      assert {:spy_and_continue, info} =
               TestExecutor.execute_spy(
                 spy_asserting_on_response(ctx.test_id),
                 request,
                 ctx.tenant_id
               )

      assert info.request_snapshot.body == nil
      assert info.request_snapshot.body_redacted == true

      # The codecs keep the whole map and add the request they matched on.
      spy_info = Map.put(info, :pipeline_request, request)

      {{status, results}, log} = with_executor_logs(fn -> record_spy(spy_info, ctx.tenant_id) end)

      # Evaluation ran on the real response: two assertions fail, one passes.
      assert status == :failure

      row = stored(ctx.test_id)
      stored_results = assertions_by_id(row.assertion_results)

      assert row.execution_type == "spy"
      assert row.execution_result == "failure"

      assert stored_results["body-contains"]["passed"] == true
      assert stored_results["body-contains"]["details"] == @marker

      assert stored_results["body-equals"]["passed"] == false
      assert stored_results["body-equals"]["assertion_type"] == "response_body"
      assert stored_results["body-equals"]["expected"] == "{}"
      assert stored_results["body-equals"]["actual"] == @marker

      assert stored_results["body-path"]["passed"] == false
      assert stored_results["body-path"]["actual"] == @marker
      assert is_binary(stored_results["body-path"]["reason"])

      assert stored_results["req-body"]["passed"] == false
      assert stored_results["req-body"]["actual"] == @marker

      assert row.request_snapshot["body"] == nil
      assert row.request_snapshot["body_redacted"] == true

      refute dump(row) =~ @token
      refute dump(row) =~ @secret

      # The result the codec holds — and turns into response headers — is
      # value-free as well.
      refute dump(results) =~ @token
      refute dump(results) =~ @secret

      header_lines = SpyInjection.build_header_lines(spy_info, status, results, nil)
      refute dump(header_lines) =~ @token

      assert log =~ "Assertion test FAILED", "the failure is still logged"
      refute log =~ @token
      refute log =~ @secret
    end

    test "the mark rides on the spy map, whatever request the codec evaluates with", ctx do
      assert {:spy_and_continue, info} =
               TestExecutor.execute_spy(
                 spy_asserting_on_response(ctx.test_id),
                 token_request(marked: true),
                 ctx.tenant_id
               )

      # Nothing but the map `execute_spy/3` returned says this request
      # carries credentials.
      unmarked_request = Map.delete(token_request(marked: true), :auth_info)
      spy_info = Map.put(info, :pipeline_request, unmarked_request)

      {status, results} = record_spy(spy_info, ctx.tenant_id)

      assert status == :failure
      refute dump(results) =~ @token
      refute dump(results) =~ @secret
      refute dump(stored(ctx.test_id)) =~ @token
    end

    test "still stores the actual values of an unmarked request", ctx do
      request = token_request(marked: false)

      assert {:spy_and_continue, info} =
               TestExecutor.execute_spy(
                 spy_asserting_on_response(ctx.test_id),
                 request,
                 ctx.tenant_id
               )

      assert info.request_snapshot.body == @request_body

      {status, _results} = record_spy(Map.put(info, :pipeline_request, request), ctx.tenant_id)
      assert status == :failure

      row = stored(ctx.test_id)
      stored_results = assertions_by_id(row.assertion_results)

      assert stored_results["body-equals"]["actual"] == @response_body
      assert stored_results["body-path"]["reason"] =~ @token
      assert row.request_snapshot["body"] == @request_body
    end
  end

  describe "an execution recorded from results the caller already holds" do
    test "is redacted on the way into the table when its snapshot is marked", ctx do
      assert {:spy_and_continue, info} =
               TestExecutor.execute_spy(
                 spy_asserting_on_response(ctx.test_id),
                 token_request(marked: true),
                 ctx.tenant_id
               )

      # Results and a response no evaluation path has touched.
      raw_results = %{
        type: :group,
        passed: false,
        assertions: [
          %{
            type: :assertion,
            assertion_type: "response_body",
            assertion_id: "raw",
            operator: "equals",
            passed: false,
            reason: "Response body is not valid JSON. Body preview: #{@response_body}",
            expected: "{}",
            actual: @response_body
          }
        ],
        groups: []
      }

      execution_id =
        TestExecutor.record_assertion_execution(
          nil,
          %{spy_test_info: %{test_id: ctx.test_id, request_snapshot: info.request_snapshot}},
          %{status_code: 200, headers: %{}, body: @response_body},
          :failure,
          raw_results,
          10,
          ctx.tenant_id
        )

      assert execution_id

      row = stored(ctx.test_id)
      [raw] = row.assertion_results["assertions"]

      assert raw["assertion_id"] == "raw"
      assert raw["passed"] == false
      assert raw["expected"] == "{}"
      assert raw["actual"] == @marker
      assert row.response_snapshot["body"] == nil
      assert row.response_snapshot["body_redacted"] == true
      assert row.response_snapshot["status_code"] == 200

      refute dump(row) =~ @token
    end
  end

  describe "a mock matched on the body of a marked request" do
    setup do
      tenant = create_tenant()
      on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
      {:ok, tenant: tenant}
    end

    defp create_token_mock(tenant) do
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "POST https://idp.example.com/oauth/token",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        response_text_body: ~s({"access_token":"mocked"}),
        response_headers: %{"content-type" => "application/json"},
        conditions: %{
          "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
          "1" => %{
            "type" => "url",
            "operator" => "equals_without_query",
            "pattern" => "https://idp.example.com/oauth/token"
          },
          "2" => %{
            "type" => "request_body",
            "operator" => "contains",
            "value" => "grant_type=client_credentials"
          },
          "3" => %{
            "type" => "header",
            "name" => "authorization",
            "operator" => "starts_with",
            "value" => "Basic "
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    # A developer writes tests; the credentials belong to an auth profile
    # only a tenant admin may write. A mock matching the token fetch would
    # hand its response script the body, and its conditions' verdicts
    # would confirm the secret one guess at a time (`TestMatcher`'s
    # "A request that carries credentials").
    test "no test matches it, while the same request unmarked is matched", %{tenant: tenant} do
      create_token_mock(tenant)

      marked =
        [marked: true]
        |> token_request()
        |> Map.merge(%{url: "https://idp.example.com/oauth/token", tenant_id: tenant.id})

      unmarked = %{marked | auth_info: %{method: "internal", redact_credentials: false}}

      assert {:ok, response} = TestExecutor.execute(unmarked, tenant.id)
      assert response.body == ~s({"access_token":"mocked"})

      assert {:error, :no_match} = TestExecutor.execute(marked, tenant.id)

      assert {{:error, :no_match}, _us, _mode} =
               TestExecutor.find_match_measured(marked, tenant.id)

      assert nil == TestExecutor.watching_spy(marked, tenant.id)
      assert {{:error, :no_match}, _us} = TestExecutor.find_switched_mock(marked, tenant.id)
    end

    test "a spy or a scripted mock never sees it", %{tenant: tenant} do
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "spy on the token endpoint",
        type: :spy,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "POST"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "scripted token mock",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: "{}",
        response_script: "return req.body",
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "POST"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      marked =
        [marked: true]
        |> token_request()
        |> Map.merge(%{url: "https://idp.example.com/oauth/token", tenant_id: tenant.id})

      assert {:error, :no_match} = TestExecutor.execute(marked, tenant.id)
      assert nil == TestExecutor.watching_spy(marked, tenant.id)
    end
  end

  describe "a spy that compares with a secret variable" do
    # A secret variable is shown to no role. A developer may still name it
    # in a spy, which resolves `{{NAME}}` for plain and secret variables
    # alike; what the spy then reports goes to the client, the execution
    # row, the Tests pages and the log, and holds the reference only.
    @variable_secret "erp-t0ken-9f3a7c21"

    setup do
      tenant = create_tenant()
      developer = create_user()
      create_membership(developer, tenant, "developer")

      for {key, value, secret?} <- [
            {"ERP_TOKEN", @variable_secret, true},
            {"REGION", "eu-north", false}
          ] do
        Alternera.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: key, value: value, is_secret: secret?, is_global: true},
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id, authorize?: false)
      end

      on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
      {:ok, tenant: tenant, developer: developer}
    end

    defp secret_spy(tenant, developer) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "spy with a secret",
          type: :spy,
          enabled: true,
          status_code: 200,
          host_pattern: "echo.example.com",
          # `exists` compares no value: the condition matches every request
          # that has the header, whatever its `value` resolves to.
          conditions: %{
            "0" => %{
              "type" => "header",
              "name" => "accept",
              "operator" => "exists",
              "value" => "{{ERP_TOKEN}}"
            }
          },
          assertions: %{
            "combinator" => "and",
            "enabled" => true,
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-status",
                "type" => "status_code",
                "operator" => "equals",
                "enabled" => true,
                "value" => "{{ERP_TOKEN}}"
              },
              %{
                "id" => "a-header",
                "type" => "response_header",
                "operator" => "equals",
                "enabled" => true,
                "header_name" => "content-type",
                "value" => "{{ERP_TOKEN}}"
              },
              %{
                "id" => "a-plain",
                "type" => "response_header",
                "operator" => "equals",
                "enabled" => true,
                "header_name" => "content-type",
                "value" => "{{REGION}}"
              }
            ]
          }
        },
        tenant: tenant.id,
        actor: developer
      )
      |> Ash.create!(tenant: tenant.id)
    end

    defp echo_request do
      %{
        method: "GET",
        url: "http://echo.example.com:80/x",
        host: "echo.example.com",
        path: "/x",
        query_string: "",
        query_params: %{},
        scheme: "http",
        port: 80,
        client_ip: "127.0.0.1",
        headers: %{"accept" => "*/*", "host" => "echo.example.com"},
        body: ""
      }
    end

    test "the client, the row, a masked viewer and the log get the reference only", ctx do
      spy = secret_spy(ctx.tenant, ctx.developer)

      assert {:spy_and_continue, info} =
               TestExecutor.execute_spy(spy, echo_request(), ctx.tenant.id)

      spy_info = Map.put(info, :pipeline_request, echo_request())

      {{status, results}, log} =
        with_executor_logs(fn -> SpyInjection.evaluate(spy_info, @response_head, 1_000, "{}") end)

      assert status == :failure

      # The response header the client that made the request receives.
      lines = SpyInjection.build_header_lines(spy_info, status, results, nil)
      {_name, reason} = List.keyfind(lines, "alternera-test-failure-reason", 0)
      refute reason =~ @variable_secret
      assert reason =~ "secret variable"
      # A plain variable's value is still part of the reason.
      assert reason =~ "eu-north"

      spy_test_info =
        %{spy_result: nil}
        |> H1PoolForwarder.stash_spy_result(spy_info, status, results)
        |> H1PoolForwarder.build_spy_test_info()

      assert HttpExchangeRecorder.create_test_execution_from_result(%{
               test_executed: true,
               spy_test_info: spy_test_info,
               headers: %{},
               exchange_id: Ecto.UUID.generate(),
               tenant_id: ctx.tenant.id
             })

      row = stored(spy.id)
      refute dump(row) =~ @variable_secret

      by_id = assertions_by_id(row.assertion_results)
      assert by_id["a-status"]["expected"] == "{{ERP_TOKEN}}"
      assert by_id["a-status"]["reason"] =~ "secret variable"
      assert by_id["a-plain"]["expected"] == "eu-north"

      refute log =~ @variable_secret
    end

    test "the conditions a request matched are recorded without the secret", ctx do
      spy = secret_spy(ctx.tenant, ctx.developer)
      TestMatcher.invalidate_for_tenant(ctx.tenant.id)

      assert {:ok, matched, context} =
               TestMatcher.find_matching_test(echo_request(), ctx.tenant.id)

      assert matched.id == spy.id
      refute dump(context) =~ @variable_secret
      assert %{matched_conditions: %{header: %{expected: "{{ERP_TOKEN}}"}}} = context
    end
  end

  describe "what is withheld" do
    test "is everything the result does not list as its own, at any depth" do
      results = %{
        passed: false,
        assertions: [
          %{assertion_id: "a", passed: false, preview: @secret, diff: %{left: @secret}}
        ],
        groups: [
          %{passed: false, assertions: [%{"assertion_id" => "b", "extracted" => @secret}]}
        ]
      }

      redacted = ExecutionRedaction.assertion_results(results)

      assert [%{assertion_id: "a", passed: false, preview: @marker, diff: @marker}] =
               redacted.assertions

      assert [%{assertions: [%{"assertion_id" => "b", "extracted" => @marker}]}] =
               redacted.groups

      refute dump(redacted) =~ @secret
      # Redacting what is already redacted changes nothing.
      assert ExecutionRedaction.assertion_results(redacted) == redacted
    end

    test "includes the message and the call arguments of a crash" do
      exception = %RuntimeError{message: "cannot compare #{@secret}"}
      stacktrace = [{__MODULE__, :compare, [@secret, "expected"], [file: ~c"x.ex", line: 1]}]

      text = ExecutionRedaction.format_crash(exception, stacktrace, true)

      assert text =~ "RuntimeError"
      assert text =~ "compare/2"
      refute text =~ @secret

      assert ExecutionRedaction.format_crash(exception, stacktrace, false) =~ @secret
    end
  end
end
