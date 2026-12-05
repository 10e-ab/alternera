defmodule Alternera.Pipelines.RunnerCallReadsLateTest do
  @moduledoc """
  A Call or a Return listed after the step whose value it reads runs after
  it (the Alternera Store's journey C). A Call is entered where its inputs
  are resolved: a phase-neutral step that writes one of them stays on the
  head with it, and a Call that reads what only the body phase can give
  follows into that phase. A called pipeline first walked in the body
  phase (a Call that follows, a script's `pipeline.call` in the body
  phase) runs its head steps that write only variables, and its Return,
  there, in list order.

  The callees come from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Runner

  # A GET carries no body, but the Call steps still run a body phase.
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
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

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

  defp caller(tenant, steps) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "caller"})
    )
  end

  defp step(pipeline, id),
    do: pipeline.flow.request |> Node.steps_in() |> Enum.find(&(&1.id == id))

  defp needs(pipeline, id), do: Map.fetch!(step(pipeline, id), :needs)

  defp run(p, body \\ ~s({"a":"x"})) do
    head = Runner.run_request(p, @request)

    {head,
     Runner.run_body([p], :request_body, body, "application/json", Runner.exchange(head.message))}
  end

  defp script(id, source, vars \\ []),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" =>
          for(
            var <- vars,
            do: %{"output" => "outputs", "key" => var, "to" => %{"in" => "vars", "name" => var}}
          )
      }
    }

  defp call(id, pipeline_id, inputs, var),
    do: %{
      "id" => id,
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => pipeline_id,
        "inputs" => for({name, value} <- inputs, do: %{"name" => name, "value" => value}),
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => var}}]
      }
    }

  defp return_from(step_id, output, extra),
    do: %{
      "id" => "result",
      "plugin" => "return",
      "settings" => %{
        "from" => Map.merge(%{"in" => "steps", "id" => step_id, "output" => output}, extra)
      }
    }

  # "Verify token": head steps only, its result the claims.
  defp verify(t),
    do:
      stored(t, "verify", [
        script("decide", ~s|return {company = "acme", token = input.token}|),
        return_from("decide", "body", %{})
      ])

  # The bearer checks of the Store's channel APIs: a Script, then a Call
  # (which counts as a body step: its callee may work on the body).
  defp bearer_steps,
    do: [
      script("bearer", ~s|outputs.bearer = "tok" return ""|, ["bearer"]),
      call("verify", "verify", [{"token", "${var.bearer}"}], "claims")
    ]

  describe "the partner price shape: a Call reads what a phase-neutral step wrote" do
    # "Business contract price": refuses a company with no contract.
    defp business(t),
      do:
        stored(t, "business", [
          script("price", """
          if input.company ~= "acme" then
            fail("forbidden", "no contract", 403)
          end
          outputs.answer = "priced:" .. input.company
          return ""
          """),
          return_from("price", "outputs", %{"key" => "answer"})
        ])

    defp partner(t),
      do:
        caller(
          t,
          bearer_steps() ++
            [
              script("identify", ~s|outputs.company = vars.claims.company return ""|, ["company"]),
              call("business", "business", [{"company", "${var.company}"}], "priced")
            ]
        )

    test "the business Call gets the company identify wrote", %{tenant: t} do
      cache(t, [verify(t), business(t)])

      {head, body} = run(partner(t))

      assert head.status == :cont
      assert body.status == :cont
      assert body.exchange.vars["company"] == "acme"
      assert body.exchange.vars["priced"] == "priced:acme"
    end

    test "identify stays on the head, where the Call reads its company", %{tenant: t} do
      cache(t, [verify(t), business(t)])
      p = partner(t)

      assert needs(p, "identify") == [:request]
      assert step(p, "identify").held_on_head == true
      assert needs(p, "business") == [:request, :request_body]
    end
  end

  describe "a Call that reads what only the body phase gives follows into it" do
    # Copies a field of the request body to `late`: a step of the body phase.
    defp body_step,
      do: %{
        "id" => "late",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "request_body", "path" => "$.a"},
          "target" => %{"in" => "vars", "name" => "late"}
        }
      }

    defp echo(t),
      do:
        stored(t, "echo", [
          script("copy", ~s|outputs.v = "got:" .. tostring(input.v) return ""|),
          return_from("copy", "outputs", %{"key" => "v"})
        ])

    test "a variable a body step wrote", %{tenant: t} do
      cache(t, [echo(t)])
      p = caller(t, [body_step(), call("c", "echo", [{"v", "${var.late}"}], "out")])

      assert needs(p, "c") == [:request_body]

      {_head, body} = run(p)
      assert body.status == :cont
      assert body.exchange.vars["out"] == "got:x"
    end

    test "the output of a body step", %{tenant: t} do
      cache(t, [echo(t)])

      p =
        caller(t, [
          script("read", ~s|outputs.a = json.decode(req.body).a return ""|),
          call("c", "echo", [{"v", "${steps.read.outputs.a}"}], "out")
        ])

      assert needs(p, "read") == [:request_body]
      assert needs(p, "c") == [:request_body]

      {_head, body} = run(p)
      assert body.status == :cont
      assert body.exchange.vars["out"] == "got:x"
    end
  end

  describe "the seller login shape: a callee first walked in the body phase" do
    # "Seller login": every step reads no body, the Return reads the
    # second step's output.
    defp login(t),
      do:
        stored(t, "login", [
          script("body", ~s|outputs.body = "creds:" .. tostring(input.email) return ""|),
          script(
            "login",
            ~s|return {sellers = {}, token = "tok-" .. steps.body.outputs.body, user = "u"}|
          ),
          return_from("login", "body", %{"path" => "token"})
        ])

    # The seller API's identify: after the bearer checks, so in the body
    # phase, it logs in with a script's pipeline.call.
    defp seller(t),
      do:
        caller(
          t,
          bearer_steps() ++
            [
              script(
                "identify",
                ~s|outputs.session = pipeline.call("login", {email = "s@x"}) return ""|,
                ["session"]
              )
            ]
        )

    test "the result is the Return's value, not the last step's body", %{tenant: t} do
      cache(t, [verify(t), login(t)])
      p = seller(t)

      assert needs(p, "identify") == [:request_body]

      {_head, body} = run(p)
      assert body.status == :cont
      assert body.exchange.vars["session"] == "tok-creds:s@x"
    end

    test "so does a Call that follows into the body phase", %{tenant: t} do
      cache(t, [login(t)])

      p =
        caller(t, [
          body_step(),
          call("c", "login", [{"email", "${var.late}"}], "session")
        ])

      assert needs(p, "c") == [:request_body]

      {_head, body} = run(p)
      assert body.status == :cont
      assert body.exchange.vars["session"] == "tok-creds:x"
    end
  end

  test "a Call that follows a Call's result runs the body phase without holding the body", %{
    tenant: t
  } do
    cache(t, [verify(t), echo(t)])

    p =
      caller(t, [
        call("verify", "verify", [{"token", "t"}], "claims"),
        call("c", "echo", [{"v", "${steps.verify.body.company}"}], "out")
      ])

    assert needs(p, "c") == [:request_body]
    assert Runner.needs_phase?([p], :request_body)
    refute Runner.holding_body_steps?([p], :request_body)

    {_head, body} = run(p)
    assert body.exchange.vars["out"] == "got:acme"
  end

  test "a Fail in a callee first walked in the body phase fails the call", %{tenant: t} do
    cache(t, [
      verify(t),
      stored(t, "guard", [
        %{
          "id" => "no",
          "plugin" => "fail",
          "settings" => %{"type" => "forbidden", "message" => "refused", "status" => 403}
        },
        script("after", ~s|outputs.v = "ran" return ""|, ["v"])
      ])
    ])

    p =
      caller(
        t,
        bearer_steps() ++
          [script("identify", ~s|outputs.r = pipeline.call("guard", {}) return ""|, ["r"])]
      )

    {_head, body} = run(p)
    assert body.status == :error
    refute body.exchange.vars["v"] == "ran"
  end

  test "a callee's step that follows its body step does not run early on the head", %{
    tenant: t
  } do
    cache(t, [
      stored(t, "late", [
        body_step(),
        script("mark", ~s|outputs.seen = tostring(vars.late) return ""|, ["seen"]),
        return_from("mark", "outputs", %{"key" => "seen"})
      ])
    ])

    p = caller(t, [call("c", "late", [], "out")])

    {_head, body} = run(p)
    assert body.status == :cont
    assert body.exchange.vars["out"] == "x"
  end

  defp mark_header,
    do: %{
      "id" => "mark",
      "plugin" => "set",
      "settings" => %{
        "values" => [%{"value" => "x", "to" => %{"in" => "request_headers", "name" => "X-Mark"}}]
      }
    }

  defp validate_api,
    do: %{
      "id" => "check-request",
      "plugin" => "validate_api",
      "settings" => %{
        "api_definition" => %{
          "name" => "Shop",
          "revision" => 1,
          "base_path" => "",
          "operations" => [
            %{
              "method" => "POST",
              "path" => "/",
              "parameters" => [],
              "request_body" => %{
                "required" => true,
                "content" => %{"application/json" => %{"type" => "object"}}
              },
              "responses" => %{}
            }
          ]
        }
      }
    }

  test "a Call that follows to a head-only callee does not hold the body", %{tenant: t} do
    cache(t, [verify(t), echo(t)])

    p =
      caller(t, [
        call("verify", "verify", [{"token", "t"}], "claims"),
        call("c", "echo", [{"v", "${steps.verify.body.company}"}], "out")
      ])

    assert needs(p, "c") == [:request_body]
    assert Runner.body_streaming(p).request == true
  end

  test "on the response side a Call follows a body step and gets the callee's Return", %{
    tenant: t
  } do
    cache(t, [
      stored(t, "echo", [
        %{
          "id" => "copy",
          "plugin" => "set",
          "settings" => %{
            "values" => [%{"value" => "got:${input.v}", "to" => %{"in" => "vars", "name" => "v"}}]
          }
        },
        %{"id" => "result", "plugin" => "return", "settings" => %{"value" => "${var.v}"}}
      ])
    ])

    read = %{
      "id" => "late",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "response_body", "path" => "$.a"},
        "target" => %{"in" => "vars", "name" => "late"}
      }
    }

    p =
      %{id: "caller", name: "caller", tenant_id: t}
      |> Map.merge(
        Runner.prepare(%{on_send: [read, call("c", "echo", [{"v", "${var.late}"}], "out")]}, %{
          tenant_id: t,
          pipeline_id: "caller"
        })
      )

    c = p.flow.response |> Node.steps_in() |> Enum.find(&(&1.id == "c"))
    assert c.needs == [:response_body]

    head = Runner.run_request(p, @request)

    response =
      Runner.run_response(
        [p],
        %{status: 200, headers: %{"content-type" => "application/json"}},
        Runner.exchange(head.message)
      )

    body =
      Runner.run_body(
        [p],
        :response_body,
        ~s({"a":"x"}),
        "application/json",
        Runner.exchange(response.message)
      )

    assert body.status == :cont
    assert body.exchange.vars["out"] == "got:x"
  end

  describe "the save" do
    defp check(t, before),
      do: FlowCheck.check_with_warnings(%{"before" => before}, %{}, tenant_id: t)

    test "takes the partner price shape without a warning", %{tenant: t} do
      cache(t, [verify(t), business(t)])

      assert {:ok, _sections, warnings} =
               check(
                 t,
                 bearer_steps() ++
                   [
                     script("identify", ~s|outputs.company = vars.claims.company return ""|, [
                       "company"
                     ]),
                     call("business", "business", [{"company", "${var.company}"}], "priced")
                   ]
               )

      refute Enum.any?(warnings, &(&1 =~ "on the head"))
    end

    test "refuses a Call that follows into the body phase a callee with head steps", %{
      tenant: t
    } do
      header = %{
        "id" => "mark",
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{"value" => "x", "to" => %{"in" => "request_headers", "name" => "X-Mark"}}
          ]
        }
      }

      cache(t, [stored(t, "marks", [header])])

      assert {:error, [{:before, message}]} =
               check(t, [body_step(), call("c", "marks", [{"v", "${var.late}"}], "out")])

      assert message =~
               "before step c: it reads what a step above it gives only in the body phase"

      assert message =~ "has steps that work on the head (mark)"
    end

    test "refuses a Call whose callee calls a pipeline with head steps", %{tenant: t} do
      cache(t, [
        stored(t, "outer", [call("inner", "marks", [], "r")]),
        stored(t, "marks", [mark_header()])
      ])

      assert {:error, [{:before, message}]} =
               check(t, [body_step(), call("c", "outer", [{"v", "${var.late}"}], "out")])

      assert message =~ "has steps that work on the head (mark)"
    end

    test "refuses a Call whose callee checks the head with Validate API", %{tenant: t} do
      cache(t, [stored(t, "checks", [validate_api()])])

      assert {:error, [{:before, message}]} =
               check(t, [body_step(), call("c", "checks", [{"v", "${var.late}"}], "out")])

      assert message =~ "has steps that work on the head (check-request)"
    end

    test "refuses a Call kept on the head because the Upstream reads its result", %{
      tenant: t
    } do
      cache(t, [echo(t)])

      # The pivot reads what its Try's catch reads (`passed.pinned`).
      upstream = %{
        "id" => "attempt",
        "type" => "try",
        "steps" => [%{"id" => "up", "type" => "upstream"}],
        "catches" => [
          %{
            "errors" => ["*"],
            "then" => "continue",
            "steps" => [
              %{
                "id" => "fallback",
                "plugin" => "respond",
                "settings" => %{"status" => 502, "body" => "${var.out}"}
              }
            ]
          }
        ]
      }

      lists = %{
        "before" => [body_step(), call("c", "echo", [{"v", "${var.late}"}], "out")],
        "implementation" => [upstream]
      }

      p = Runner.prepare(lists, %{tenant_id: t, pipeline_id: "caller"})
      assert needs(p, "c") == [:request, :request_body]

      assert {:error, [{:before, message}]} =
               FlowCheck.check_with_warnings(lists, %{}, tenant_id: t)

      assert message =~ "or the Upstream, reads its result"
    end

    test "refuses a Call kept on the head by a head step that reads its result", %{tenant: t} do
      cache(t, [echo(t)])

      header = %{
        "id" => "mark",
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{"value" => "${var.out}", "to" => %{"in" => "request_headers", "name" => "X-Out"}}
          ]
        }
      }

      assert {:error, [{:before, message}]} =
               check(t, [body_step(), call("c", "echo", [{"v", "${var.late}"}], "out"), header])

      assert message =~
               "before step c: it reads what a step above it gives only in the body phase"

      assert message =~ "a step below it that runs on the head, or the Upstream, reads its result"
    end
  end
end
