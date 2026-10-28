defmodule AlterneraProxy.Pipelines.MatchTestDryRunTest do
  @moduledoc """
  The match tester sends nothing: it runs the matched pipelines as a dry
  run, as the editor's preview does (`dry_run?`), so a step that reaches
  outside (a Request step) says what it would call instead of calling,
  also inside a pipeline a Call step runs, and the steps after it go on.

  async: false — the Request step's forward side is stubbed through the
  application env.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Pipelines.MatchTest
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # Every real call reaches the test, which refuses any.
    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})

      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: ~s({"ok":true}),
         exchange_id: "child-exchange-1"
       }}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = TestHelpers.create_tenant()

    proxy_user =
      TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    {:ok, tenant: tenant, proxy_user: proxy_user}
  end

  defp request_step(proxy_user),
    do: %{
      "id" => "check",
      "plugin" => "request",
      "settings" => %{
        "url" => "https://dependency.example/status",
        "target" => %{"in" => "vars", "name" => "checked"},
        "proxy_user_id" => proxy_user.id
      }
    }

  @after_check %{
    "id" => "mark",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Checked" => "1"}}]}
  }

  defp add_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "shop.example.test",
          priority: 10,
          implementation: [%{"id" => "next", "plugin" => "continue"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp steps(result), do: result.pipelines |> Enum.flat_map(& &1.steps)

  test "a Request step says what it would call and calls nothing; the steps after it run",
       %{tenant: tenant, proxy_user: proxy_user} do
    add_pipeline(tenant, %{before: [request_step(proxy_user), @after_check]})

    assert {:ok, result} =
             MatchTest.run(tenant.id, %{method: "GET", url: "https://shop.example.test/cart"})

    refute_received {:called, _call}

    assert %{summary: %{would_call: "GET https://dependency.example/status"}} =
             Enum.find(steps(result), &(&1.id == "check"))

    assert result.transformed.headers["X-Checked"] == "1"
  end

  test "a Request step in a pipeline a Call runs calls nothing either",
       %{tenant: tenant, proxy_user: proxy_user} do
    callee =
      add_pipeline(tenant, %{
        name: "dependency check",
        host_pattern: "callee.example.test",
        before: [request_step(proxy_user)]
      })

    add_pipeline(tenant, %{
      before: [
        %{
          "id" => "run-check",
          "plugin" => "call",
          "settings" => %{"pipeline_id" => callee.id, "targets" => []}
        }
      ]
    })

    assert {:ok, _result} =
             MatchTest.run(tenant.id, %{method: "GET", url: "https://shop.example.test/cart"})

    refute_received {:called, _call}
  end
end
