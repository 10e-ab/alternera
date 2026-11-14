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
        ~s({"Messages":[{"MessageId":"m-1","ReceiptHandle":"h-1","Body":"{\\"id\\":7}"}]})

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
end
