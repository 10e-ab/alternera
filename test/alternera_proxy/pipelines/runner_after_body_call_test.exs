defmodule AlterneraProxy.Pipelines.RunnerAfterBodyCallTest do
  @moduledoc """
  A step listed after a step of the body phase runs after it (finding F3 of
  the Alternera Store): a phase-neutral step (it reads no body and writes
  only variables) runs in the body phase, after a Call whose callee works
  on the body, whether it reads the Call's result or nothing at all. A step
  that can run only on the head still runs before it, and the save warns.

  The callees come from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner

  @request %{
    method: "POST",
    host: "h",
    url: "http://h/",
    path: "/",
    headers: %{"content-type" => "application/json"}
  }

  setup do
    tenant = Ecto.UUID.generate()
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

    # The callee reads the request body, so the Call runs in the body phase.
    :ets.insert(
      :pipelines_cache,
      {{tenant, :pipelines}, [stored(tenant, "bank", [body_step(), returns("${var.late}")])]}
    )

    %{tenant: tenant}
  end

  defp stored(tenant, id, implementation),
    do: %{
      id: id,
      name: id,
      tenant_id: tenant,
      enabled: true,
      before: [],
      implementation: implementation,
      after: [],
      on_error: []
    }

  defp body_step,
    do: %{
      "id" => "late",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "request_body", "path" => "$.a"},
        "target" => %{"in" => "vars", "name" => "late"}
      }
    }

  defp returns(value),
    do: %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => value}}

  defp take, do: %{"id" => "take", "plugin" => "call", "settings" => %{"pipeline_id" => "bank"}}

  defp set(id, var, value),
    do: %{
      "id" => id,
      "plugin" => "set",
      "settings" => %{"values" => [%{"value" => value, "to" => %{"in" => "vars", "name" => var}}]}
    }

  defp caller(tenant, steps) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "caller"})
    )
  end

  defp needs(pipeline, id),
    do:
      pipeline.flow.request |> Node.steps_in() |> Enum.find(&(&1.id == id)) |> Map.fetch!(:needs)

  defp run(p) do
    head = Runner.run_request(p, @request)

    {head,
     Runner.run_body(
       [p],
       :request_body,
       ~s({"a":"x"}),
       "application/json",
       Runner.exchange(head.message)
     )}
  end

  defp ran(result),
    do:
      result.outcomes
      |> List.flatten()
      |> Enum.reject(&(&1.outcome == :skipped))
      |> Enum.map(& &1.id)

  test "a Set that reads nothing runs after a body-phase Call, in list order", %{tenant: t} do
    p = caller(t, [take(), set("done", "status", "done")])

    assert needs(p, "done") == [:request_body]

    {head, body} = run(p)

    # The head walk passes it by: it is recorded skipped there.
    assert %{outcome: :skipped} = Enum.find(List.flatten(head.outcomes), &(&1.id == "done"))
    assert ran(body) |> Enum.filter(&(&1 in ["take", "done"])) == ["take", "done"]
    assert body.exchange.vars["status"] == "done"
  end

  test "a Set that reads the Call's body gets what the callee returned", %{tenant: t} do
    record = %{
      "id" => "record",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return vars.status .. ":" .. tostring(vars.copy)|,
        "target" => %{"in" => "vars", "name" => "recorded"}
      }
    }

    p =
      caller(t, [
        %{"id" => "offer", "type" => "try", "steps" => [take()]},
        set("copy", "copy", "${steps.take.body}"),
        set("done", "status", "done"),
        record
      ])

    for id <- ~w(copy done record), do: assert(needs(p, id) == [:request_body])

    {_head, body} = run(p)

    assert body.exchange.vars["copy"] == "x"
    assert body.exchange.vars["recorded"] == "done:x"
  end

  describe "a step that stays on the head reads what a phase-neutral step writes" do
    defp tag_header(id),
      do: %{
        "id" => id,
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{"value" => "${var.tag}", "to" => %{"in" => "request_headers", "name" => "X-Tag"}}
          ]
        }
      }

    test "the Set stays on the head, so the header gets its value", %{tenant: t} do
      p = caller(t, [take(), set("tag", "tag", "a"), tag_header("mark")])

      assert needs(p, "tag") == [:request]
      assert needs(p, "mark") == [:request]

      head = Runner.run_request(p, @request)
      assert head.message.headers["X-Tag"] == "a"
    end

    test "a Set the held one reads from stays on the head too", %{tenant: t} do
      p =
        caller(t, [
          take(),
          set("base", "base", "a"),
          set("tag", "tag", "${var.base}"),
          tag_header("mark")
        ])

      for id <- ~w(base tag mark), do: assert(needs(p, id) == [:request])
    end

    test "the save names the Set and the header step", %{tenant: t} do
      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(
                 %{"before" => [take(), set("tag", "tag", "a"), tag_header("mark")]},
                 %{},
                 tenant_id: t
               )

      assert Enum.any?(
               warnings,
               &(&1 =~ "before step tag: it stays on the head, before step take")
             )

      assert Enum.any?(
               warnings,
               &(&1 =~ "before step mark: it runs on the head, before step take")
             )
    end

    test "after a Call to a head-only callee nothing is warned", %{tenant: t} do
      :ets.insert(
        :pipelines_cache,
        {{t, :pipelines}, [stored(t, "bank", [body_step()]), stored(t, "plain", [returns("ok")])]}
      )

      plain = put_in(take(), ["settings", "pipeline_id"], "plain")

      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(
                 %{"before" => [plain, set("tag", "tag", "a"), tag_header("mark")]},
                 %{},
                 tenant_id: t
               )

      refute Enum.any?(warnings, &(&1 =~ "on the head, before step"))
    end
  end

  test "on the response side the Upstream's variables do not hold a Set on the head", %{
    tenant: t
  } do
    response_script = %{
      "id" => "read",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "response_body", "path" => "$.a"},
        "target" => %{"in" => "vars", "name" => "copy"}
      }
    }

    p =
      Runner.prepare(
        %{
          before: [],
          implementation: [
            %{
              "id" => "up",
              "plugin" => "upstream",
              "settings" => %{"url" => "http://${var.backend}/"}
            }
          ],
          after: [response_script, set("backend", "backend", "done")]
        },
        %{tenant_id: t, pipeline_id: "caller"}
      )

    backend =
      p.flow.response |> Node.steps_in() |> Enum.find(&(&1.id == "backend"))

    assert backend.needs == [:response_body]
  end

  describe "the save warns about a head step after a body step" do
    defp header(id),
      do: %{
        "id" => id,
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{"value" => "1", "to" => %{"in" => "request_headers", "name" => "X-Seen"}}
          ]
        }
      }

    defp body_script(id),
      do: %{
        "id" => id,
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return req.body",
          "target" => %{"in" => "vars", "name" => "copy"}
        }
      }

    defp warnings(sections, tenant) do
      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(sections, %{}, tenant_id: tenant)

      Enum.filter(warnings, &String.contains?(&1, "runs on the head, before step"))
    end

    test "after a step that reads the body", %{tenant: t} do
      assert [warning] =
               warnings(%{"before" => [body_script("read"), header("mark")]}, t)

      assert warning =~ "before step mark: it runs on the head, before step read listed above it"
    end

    test "after a Call whose callee works on the body", %{tenant: t} do
      assert [warning] = warnings(%{"before" => [take(), header("mark")]}, t)
      assert warning =~ "before step mark: it runs on the head, before step take"
    end

    test "not after a Call whose callee runs on the head only", %{tenant: t} do
      head_only = put_in(take(), ["settings", "pipeline_id"], "plain")

      :ets.insert(
        :pipelines_cache,
        {{t, :pipelines}, [stored(t, "bank", [body_step()]), stored(t, "plain", [returns("ok")])]}
      )

      assert warnings(%{"before" => [head_only, header("mark")]}, t) == []
    end

    test "after two body steps it names the first", %{tenant: t} do
      assert [warning] =
               warnings(%{"before" => [body_script("read"), take(), header("mark")]}, t)

      assert warning =~ "before step mark: it runs on the head, before step read listed above it"
    end

    test "not for a head step listed above the body step", %{tenant: t} do
      assert warnings(%{"before" => [header("mark"), body_script("read")]}, t) == []
    end
  end
end
