defmodule AlterneraProxy.Pipelines.RequestCompiledParityTest do
  @moduledoc """
  T178: a pipeline with a Request step (the forward side stubbed) does the
  same compiled and interpreted: the same call, the same response written
  to the target, the same request after the steps.

  async: false — the stub is installed through the application env. A
  DataCase: the evaluation reads the tenant's variables, which needs a
  sandbox owner of the test's own.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Pipelines

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})
      {:ok, %{status: 200, headers: [], body: "checked-ok", exchange_id: "child"}}
    end
  end

  @tenant "00000000-0000-0000-0000-000000000000"
  @user "0192f0c4-0000-7000-8000-000000000001"

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  defp pipeline do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "request parity",
      "enabled" => true,
      "priority" => 100,
      "continue" => false,
      "host_pattern" => "*",
      "conditions" => [],
      "on_receive" => [
        %{
          "plugin" => "request",
          "id" => "check",
          "settings" => %{
            "method" => "GET",
            "url" => "https://service.example/check${path}",
            "target" => %{"in" => "request_headers", "name" => "X-Checked"},
            "proxy_user_id" => @user
          }
        }
      ],
      "on_send" => []
    }
  end

  defp request do
    %{
      method: "GET",
      path: "/orders",
      host: "example.com",
      headers: %{"host" => "example.com"},
      query_string: "",
      scheme: "https",
      port: 443,
      client_ip: "10.0.0.1",
      body: nil
    }
  end

  defp interpreted(p) do
    struct = %{
      id: p["id"],
      name: p["name"],
      priority: p["priority"],
      continue: false,
      host_pattern: p["host_pattern"],
      conditions: [],
      on_receive: p["on_receive"],
      on_send: [],
      on_error: []
    }

    {:ok, tracked, _applied} =
      Pipelines.Evaluator.evaluate(request(), @tenant, [struct], compiled_version_override: 0)

    tracked
  end

  defp compiled(p) do
    {:ok, result} = Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), [p], version: 1)
    {transformed, _matched} = result.module_name.evaluate_cascade(request())
    transformed
  end

  test "compiled and interpreted make the same call and write the same header" do
    p = pipeline()

    interpreted = interpreted(p)
    assert_received {:called, i_call}

    compiled = compiled(p)
    assert_received {:called, c_call}

    assert Map.take(c_call, [:method, :url, :headers, :body, :proxy_user_id, :depth]) ==
             Map.take(i_call, [:method, :url, :headers, :body, :proxy_user_id, :depth])

    assert i_call.url == "https://service.example/check/orders"
    assert interpreted.headers["X-Checked"] == "checked-ok"
    assert compiled.headers["X-Checked"] == interpreted.headers["X-Checked"]
  end
end
