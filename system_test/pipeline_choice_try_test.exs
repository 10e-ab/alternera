# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineChoiceTryTest do
  @moduledoc """
  Choice and try through the live proxy (quickstart §5):

    1. A choice on a header: each request gets its branch's rewrite, or
       `otherwise`.
    2. A choice on a variable an earlier Transform set.
    3. On send, a choice on `response_status` class 5xx tags only
       error responses.
    4. A try whose step fails: the catch runs and `then: continue` lets
       the request through.

  Pipelines are named `Test: ChoiceTry …`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_choice_try_test.exs
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    {:ok, ctx: H.setup_context!("Test: ChoiceTry")}
  end

  defp header_is(name, value),
    do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}

  defp echo_header(path, header) do
    {:ok, _} = TestServer.start(scheme: :http)
    echo_route(path, header)
  end

  # One more answer from the running TestServer: each route answers once.
  defp echo_route(path, header) do
    parent = self()

    TestServer.add(path,
      via: :get,
      to: fn conn ->
        send(parent, {:seen, Plug.Conn.get_req_header(conn, header)})
        Plug.Conn.send_resp(conn, 200, "ok")
      end
    )
  end

  test "1. a choice on a header", %{ctx: ctx} do
    H.create_pipeline!(ctx, "header", "/choice-header", %{
      on_receive: [
        %{
          "type" => "choice",
          "branches" => [
            %{
              "when" => [header_is("X-Tier", "gold")],
              "steps" => [H.set_header("X-Branch", "gold")]
            }
          ],
          "otherwise" => [H.set_header("X-Branch", "other")]
        }
      ]
    })

    {:ok, _} = TestServer.start(scheme: :http)

    for {tier, expected} <- [{"gold", "gold"}, {"lead", "other"}] do
      echo_route("/choice-header", "x-branch")

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/choice-header"),
          headers: [{"x-tier", tier}]
        )

      assert response.status == 200
      assert_receive {:seen, [^expected]}, 5_000
    end
  end

  test "2. a choice on a variable an earlier step set", %{ctx: ctx} do
    copy = %{
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "request_headers", "name" => "X-Kind"},
        "target" => %{"in" => "vars", "name" => "kind"}
      }
    }

    var_is = %{"type" => "var", "name" => "kind", "operator" => "equals", "value" => "gold"}

    H.create_pipeline!(ctx, "var", "/choice-var", %{
      on_receive: [
        copy,
        %{
          "type" => "choice",
          "branches" => [%{"when" => [var_is], "steps" => [H.set_header("X-Branch", "var-gold")]}]
        }
      ]
    })

    echo_header("/choice-var", "x-branch")

    {response, _} =
      SystemTestHelper.make_proxy_request(
        to: TestServer.url("/choice-var"),
        headers: [{"x-kind", "gold"}]
      )

    assert response.status == 200
    assert_receive {:seen, ["var-gold"]}, 5_000
  end

  test "3. response_status class 5xx tags only error responses", %{ctx: ctx} do
    {:ok, _} = TestServer.start(scheme: :http)
    TestServer.add("/choice-status/ok", via: :get, to: &Plug.Conn.send_resp(&1, 200, "ok"))
    TestServer.add("/choice-status/bad", via: :get, to: &Plug.Conn.send_resp(&1, 503, "bad"))

    five = %{"type" => "response_status", "operator" => "class", "value" => "5xx"}

    H.create_pipeline!(ctx, "status", "/choice-status", %{
      on_send: [
        %{
          "type" => "choice",
          "branches" => [%{"when" => [five], "steps" => [H.set_header("X-Error", "yes")]}]
        }
      ]
    })

    {ok, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/choice-status/ok"))
    {bad, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/choice-status/bad"))

    refute header(ok, "x-error")
    assert header(bad, "x-error") == "yes"
  end

  test "4. a try catches a failure and continues", %{ctx: ctx} do
    echo_header("/try-continue", "x-caught")

    H.create_pipeline!(ctx, "try", "/try-continue", %{
      on_receive: [
        %{
          "type" => "try",
          "steps" => [H.fail("flaky", "boom")],
          "catches" => [
            %{
              "errors" => ["flaky"],
              "then" => "continue",
              "steps" => [H.set_header("X-Caught", "${error.type}")]
            }
          ]
        }
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/try-continue"))

    assert response.status == 200
    assert_receive {:seen, ["flaky"]}, 5_000
  end

  defp header(response, name),
    do: Enum.find_value(response.headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
