defmodule AlterneraProxy.Plugins.SqsRunTest do
  @moduledoc """
  An Amazon SQS step run by the proxy's runner, the forward side stubbed:
  its secret access key, a `reveal: true` field, is revealed from the
  tenant's secrets (`Plugins.PluginHost.reveal_secret/2`) to sign the call,
  and the value is in no part of the call, the outcome or the summary.

  async: false — the forward side is stubbed through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines.CallHarness
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Sqs.SigV4

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})

      body =
        Application.get_env(
          :alternera_proxy,
          :sqs_run_test_body,
          ~s({"Messages":[{"MessageId":"m-1","ReceiptHandle":"h-1","Body":"{\\"id\\":7}"}]})
        )

      {:ok, %{status: 200, headers: [], body: body, exchange_id: "call-exchange-1"}}
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"
  @secret "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
  @queue "https://sqs.eu-north-1.amazonaws.com/123456789012/orders"

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :sqs_run_test_body)

      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = AlterneraProxy.TestHelpers.create_tenant()
    create_variable(tenant.id, "AWS_SECRET_ACCESS_KEY", @secret, secret: true)
    create_variable(tenant.id, "AWS_ACCESS_KEY_ID", "AKIDEXAMPLE")
    %{tenant: tenant}
  end

  defp pipeline(tenant) do
    sections = %{
      on_receive: [
        %{
          "plugin" => "configuration",
          "id" => "aws",
          "settings" => %{
            "plugins" => %{
              "sqs" => %{
                "access_key_id" => "{{AWS_ACCESS_KEY_ID}}",
                "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}"
              }
            }
          }
        },
        %{
          "plugin" => "sqs",
          "id" => "poll",
          "settings" => %{
            "operation" => "receive",
            "queue_url" => @queue,
            "proxy_user_id" => @user,
            "targets" => [%{"output" => "messages", "to" => %{"in" => "vars", "name" => "msgs"}}]
          }
        }
      ]
    }

    identity = %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}
    Map.merge(%{id: "p", name: "r", tenant_id: tenant.id}, Runner.prepare(sections, identity))
  end

  defp request(tenant),
    do: %{
      id: "exchange-1",
      method: "GET",
      url: "http://h/x",
      path: "/x",
      headers: %{},
      tenant_id: tenant.id
    }

  test "a Configuration step's key pair signs the call; the secret is nowhere", %{tenant: tenant} do
    result = Runner.run_request(pipeline(tenant), request(tenant))
    assert %Runner.Result{status: :cont} = result

    assert_receive {:called, call}
    assert call.method == "POST"
    assert call.url == "https://sqs.eu-north-1.amazonaws.com/"

    headers = Map.new(call.headers, fn {name, value} -> {String.downcase(name), value} end)
    amz_date = headers["x-amz-date"]

    expected =
      SigV4.authorization(
        %{
          method: "POST",
          path: "/",
          query: [],
          headers: [
            {"host", "sqs.eu-north-1.amazonaws.com"},
            {"content-type", headers["content-type"]},
            {"x-amz-date", amz_date},
            {"x-amz-target", "AmazonSQS.ReceiveMessage"}
          ],
          body: IO.iodata_to_binary(call.body)
        },
        %{
          access_key_id: "AKIDEXAMPLE",
          secret_access_key: @secret,
          region: "eu-north-1",
          service: "sqs",
          amz_date: amz_date
        }
      )

    assert headers["authorization"] == expected

    printed = inspect({call, result}, limit: :infinity, printable_limit: :infinity)
    refute printed =~ @secret

    assert [%{"message_id" => "m-1", "json" => %{"id" => 7}}] =
             result.message.pipeline_vars["msgs"]
  end

  # Finding F39 of the alternera-store demo: a Call counts as a body step, so
  # the Choice after it waits for the body, and a For each item, which runs
  # one phase, passed it over: the delete in it never ran, with no error.
  test "a delete in a Choice after a Call runs for every element of a For each",
       %{tenant: tenant} do
    cache_work(tenant)

    delete = %{
      "plugin" => "sqs",
      "id" => "del",
      "settings" => %{
        "operation" => "delete",
        "queue_url" => @queue,
        "proxy_user_id" => @user,
        "access_key_id" => "{{AWS_ACCESS_KEY_ID}}",
        "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}",
        "receipt_handle" => "${input.item.receipt_handle}"
      }
    }

    loop = %{
      "id" => "settle-each",
      "type" => "for_each",
      "settings" => %{"each" => %{"in" => "vars", "name" => "msgs"}},
      "steps" => [
        %{"id" => "post", "plugin" => "call", "settings" => %{"pipeline_id" => "work"}},
        %{
          "id" => "settle",
          "type" => "choice",
          "branches" => [
            %{
              "when" => [%{"type" => "method", "operator" => "equals", "value" => "GET"}],
              "steps" => [delete]
            }
          ]
        }
      ]
    }

    messages = %{
      "id" => "msgs",
      "plugin" => "set",
      "settings" => %{
        "values" => [
          %{
            "to" => %{"in" => "vars", "name" => "msgs"},
            "value" => [
              %{"receipt_handle" => "h-1"},
              %{"receipt_handle" => "h-2"},
              %{"receipt_handle" => "h-3"}
            ]
          }
        ]
      }
    }

    identity = %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}

    pipeline =
      Map.merge(
        %{id: "p", name: "r", tenant_id: tenant.id},
        Runner.prepare(%{on_receive: [messages, loop]}, identity)
      )

    assert %Runner.Result{status: :cont} = Runner.run_request(pipeline, request(tenant))

    handles =
      for _ <- 1..3 do
        assert_receive {:called, call}
        headers = Map.new(call.headers, fn {name, value} -> {String.downcase(name), value} end)
        assert headers["x-amz-target"] == "AmazonSQS.DeleteMessage"
        Jason.decode!(IO.iodata_to_binary(call.body))["ReceiptHandle"]
      end

    assert handles == ["h-1", "h-2", "h-3"]
    refute_receive {:called, _call}
  end

  # The schedule's shape of a consumer: an empty receive returns
  # (`when_empty: return`) in the head phase, and a callee that returned
  # has ended, so the body phase does not run its delete with no message
  # (which failed `invalid_config` on every poll of an idle queue).
  test "an empty receive in a scheduled run ends it, with no delete", %{tenant: tenant} do
    Application.put_env(:alternera_proxy, :sqs_run_test_body, ~s({"Messages":[]}))

    cache_work(tenant)

    sqs = fn id, settings ->
      %{
        "plugin" => "sqs",
        "id" => id,
        "settings" =>
          Map.merge(
            %{
              "queue_url" => @queue,
              "proxy_user_id" => @user,
              "access_key_id" => "{{AWS_ACCESS_KEY_ID}}",
              "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}"
            },
            settings
          )
      }
    end

    consumer =
      %{id: "consumer", name: "consumer", tenant_id: tenant.id}
      |> Map.merge(
        Runner.prepare(
          %{
            implementation: [
              sqs.("poll", %{
                "operation" => "receive",
                "when_empty" => "return",
                "targets" => [
                  %{"output" => "messages", "to" => %{"in" => "vars", "name" => "msgs"}}
                ]
              }),
              %{"id" => "post", "plugin" => "call", "settings" => %{"pipeline_id" => "work"}},
              %{
                "id" => "settle",
                "type" => "choice",
                "branches" => [
                  %{
                    "when" => [%{"type" => "method", "operator" => "equals", "value" => "GET"}],
                    "steps" => [
                      sqs.("del", %{
                        "operation" => "delete",
                        "receipt_handle" => "${var.msgs[0].receipt_handle}"
                      })
                    ]
                  }
                ]
              }
            ]
          },
          %{tenant_id: tenant.id, pipeline_id: "consumer", pipeline_name: "consumer"}
        )
      )

    harness = CallHarness.scheduled_caller(consumer, %{}, tenant_id: tenant.id)

    # The Call counts as a body step, so the harness's Respond after it
    # waits for the body: the head goes on, and the body phase answers.
    head = Runner.run_request(harness, request(tenant))
    assert head.status == :cont

    body = Runner.run_body([harness], :request_body, "", nil, Runner.exchange(head.message))
    assert body.status == :respond

    assert_receive {:called, receive}
    assert target(receive) == "AmazonSQS.ReceiveMessage"
    refute_receive {:called, _delete}

    outcomes = flat(head.outcomes) ++ flat(body.outcomes)
    refute Enum.any?(outcomes, &(&1.id == "del"))
    refute Enum.any?(outcomes, &(&1[:error] not in [nil, ""]))
  end

  defp target(call) do
    call.headers
    |> Map.new(fn {name, value} -> {String.downcase(name), value} end)
    |> Map.get("x-amz-target")
  end

  defp flat(outcomes),
    do:
      outcomes
      |> List.flatten()
      |> Enum.flat_map(&[&1 | flat(Map.get(&1, :calls, []))])

  # A called pipeline `work` that returns "ok", in the engine's cache of
  # `tenant`'s pipelines (`Pipelines.CallTargets`).
  defp cache_work(tenant) do
    work = %{
      id: "work",
      name: "work",
      tenant_id: tenant.id,
      enabled: true,
      before: [],
      implementation: [%{"id" => "ok", "plugin" => "return", "settings" => %{"value" => "ok"}}],
      after: [],
      on_error: []
    }

    :ets.insert(:pipelines_cache, {{tenant.id, :pipelines}, [work]})
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant.id, :pipelines}) end)
  end
end
