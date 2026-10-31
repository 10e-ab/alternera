defmodule AlterneraProxy.Pipelines.RunnerCallInputsTest do
  @moduledoc """
  Call with inputs and a result at the runner level (spec 056 S4,
  `contracts/call-inputs-return.md` cases 1, 2, 3, 3b, 4, 5 and 7): a Call
  step passes named inputs (a `value` template or a `from` location), the
  callee reads them as the `input` location, `${input.<name>}` and the
  `input` condition, and the callee's result (what a Return names, or the
  default output of its last producing step) is the Call step's `body`
  output. Each call runs with fresh step outputs; the caller's own inputs
  are there again after a call it makes.

  The callee comes from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.

  async: false — the Request step's forward side is stubbed through the
  application env (case 3b).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Settings

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(_call, _opts) do
      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: ~s({"part":"AB-12"}),
         exchange_id: "call-1"
       }}
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"
  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      :ets.delete(:pipelines_cache, {tenant, :pipelines})

      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    %{tenant: tenant}
  end

  # ── building blocks ────────────────────────────────────────────────────

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp stored(tenant, id, sections) do
    Map.merge(
      %{
        id: id,
        name: id,
        tenant_id: tenant,
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      sections
    )
  end

  defp caller(tenant, sections) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "caller"}))
  end

  defp call(step_id, callee, inputs \\ []),
    do: %{
      "id" => step_id,
      "plugin" => "call",
      "settings" => %{"pipeline_id" => callee, "inputs" => inputs, "targets" => []}
    }

  defp value(name, template), do: %{"name" => name, "value" => template}
  defp from(name, location), do: %{"name" => name, "from" => location}

  # Copies `source` (a location) into the request header `name`.
  defp copy(id, source, name),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => source,
        "target" => %{"in" => "request_headers", "name" => name}
      }
    }

  defp input(name), do: %{"in" => "input", "name" => name}
  defp output(id), do: %{"in" => "steps", "id" => id, "output" => "body"}

  defp set(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  # A Script whose returned value is its default output: a producing step.
  defp produce(id, value),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return "#{value}"|,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "unused"}}]
      }
    }

  defp return_from(location),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"from" => location}}

  defp return_value(template),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

  defp fail(type),
    do: %{
      "id" => "fail",
      "plugin" => "fail",
      "settings" => %{"type" => type, "message" => "boom"}
    }

  defp header(result, name), do: result.message.headers[name]

  defp quiet(fun) do
    capture_log(fn -> send(self(), {:quiet, fun.()}) end)
    assert_received {:quiet, value}
    value
  end

  # ── case 1: the callee reads its inputs ────────────────────────────────

  describe "case 1: the callee sees the inputs the Call passes" do
    test "as the input location", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [copy("c", input("item_number"), "X-Item")]})])

      p = caller(t, %{before: [call("get", "part", [value("item_number", "AB-12")])]})
      result = Runner.run_request(p, @request)

      assert result.status == :cont
      assert header(result, "X-Item") == "AB-12"
    end

    test "as ${input.<name>} in a template", %{tenant: t} do
      respond = %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "part ${input.item_number}"}
      }

      cache(t, [stored(t, "part", %{implementation: [respond]})])

      p = caller(t, %{before: [call("get", "part", [value("item_number", "AB-12")])]})
      result = Runner.run_request(p, @request)

      assert result.status == :respond
      assert result.answer.body == "part AB-12"
    end

    test "as the input condition", %{tenant: t} do
      choice = %{
        "id" => "skip-packages",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [
              %{
                "type" => "input",
                "name" => "skip_package_parts",
                "operator" => "equals",
                "value" => "true"
              }
            ],
            "steps" => [set("skipped", "X-Packages", "skipped")]
          }
        ],
        "otherwise" => [set("fetched", "X-Packages", "fetched")]
      }

      cache(t, [stored(t, "part", %{implementation: [choice]})])

      p = caller(t, %{before: [call("get", "part", [value("skip_package_parts", "true")])]})
      assert header(Runner.run_request(p, @request), "X-Packages") == "skipped"
    end

    test "a value template resolves in the caller, against the caller's steps", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [copy("c", input("item_number"), "X-Item")]})])

      p =
        caller(t, %{
          before: [
            produce("id", "AB-12"),
            call("get", "part", [value("item_number", "${steps.id.body}")])
          ]
        })

      assert header(Runner.run_request(p, @request), "X-Item") == "AB-12"
    end

    test "a from input reads a location of the caller", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [copy("c", input("who"), "X-Seen-User")]})])

      p =
        caller(t, %{
          before: [
            call("get", "part", [from("who", %{"in" => "request_headers", "name" => "X-User"})])
          ]
        })

      request = %{@request | headers: %{"X-User" => "ada"}}
      assert header(Runner.run_request(p, request), "X-Seen-User") == "ada"
    end
  end

  # ── D2: a path parameter passed on as an input ─────────────────────────

  describe "D2: a callee reads none of its caller's path values" do
    test "${path.id} in a Call input passes the caller's value on", %{tenant: t} do
      path_value = %{"in" => "path", "name" => "id"}

      cache(t, [
        stored(t, "part", %{
          implementation: [
            copy("item", input("item_number"), "X-Item"),
            copy("own-path", path_value, "X-Callee-Path")
          ]
        })
      ])

      caller =
        caller(t, %{
          before: [
            call("get", "part", [value("item_number", "${path.id}")]),
            copy("after", path_value, "X-Caller-Path")
          ]
        })
        |> Map.put(:conditions, [
          %{"type" => "path", "operator" => "template", "pattern" => "/parts/{id}"}
        ])

      request = %{@request | path: "/parts/AB-12", url: "http://h/parts/AB-12"}
      {request, _applied, _continue?} = quiet(fn -> Runner.cascade_step(caller, request) end)

      assert request.headers["X-Item"] == "AB-12"
      assert request.headers["X-Callee-Path"] in [nil, ""]
      assert request.headers["X-Caller-Path"] == "AB-12"
    end
  end

  describe "an input's size" do
    test "a value over the variable cap fails the Call step with input_error", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [copy("c", input("blob"), "X-Blob")]})])

      # The cap is the tenant's body inspection size, at least 64 KiB.
      cap = max(Settings.get_body_inspect_max_bytes(t), Location.max_var_bytes())

      big = String.duplicate("x", cap + 1)
      request = %{@request | headers: %{"X-Big" => big}}

      p =
        caller(t, %{
          before: [
            call("get", "part", [from("blob", %{"in" => "request_headers", "name" => "X-Big"})])
          ]
        })

      result = quiet(fn -> Runner.run_request(p, request) end)

      assert result.status == :error
      assert result.error.type == "input_error"
      assert result.error.message =~ "input blob"
    end
  end

  # ── case 2: an input not passed ────────────────────────────────────────

  describe "case 2: an input that was not passed reads as missing" do
    test "the input condition with exists is false", %{tenant: t} do
      choice = %{
        "id" => "given",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [%{"type" => "input", "name" => "item_number", "operator" => "exists"}],
            "steps" => [set("present", "X-Given", "present")]
          }
        ],
        "otherwise" => [set("absent", "X-Given", "absent")]
      }

      cache(t, [stored(t, "part", %{implementation: [choice]})])

      p = caller(t, %{before: [call("get", "part", [value("other", "x")])]})
      assert header(Runner.run_request(p, @request), "X-Given") == "absent"
    end

    test "the caller's own inputs are not the callee's, and are there again after", %{
      tenant: t
    } do
      # outer → mid (a=1) → inner (no inputs); mid reads `a` after its call.
      cache(t, [
        stored(t, "inner", %{implementation: [copy("in", input("a"), "X-Inner-A")]}),
        stored(t, "mid", %{
          implementation: [call("deeper", "inner"), copy("after", input("a"), "X-Mid-A")]
        })
      ])

      p = caller(t, %{before: [call("get", "mid", [value("a", "1")])]})
      result = Runner.run_request(p, @request)

      assert header(result, "X-Mid-A") == "1"
      assert header(result, "X-Inner-A") in [nil, ""]
    end
  end

  # ── case 3: the result without Return ──────────────────────────────────

  describe "case 3: without a Return the result is the last producing step's output" do
    test "the Call step's body output is what the callee's last step produced", %{tenant: t} do
      cache(t, [
        stored(t, "part", %{implementation: [produce("first", "one"), produce("last", "X")]})
      ])

      p = caller(t, %{before: [call("get", "part"), copy("read", output("get"), "X-Got")]})
      assert header(Runner.run_request(p, @request), "X-Got") == "X"
    end

    test "3b: a targetless Request that ends the section is the result", %{tenant: t} do
      request_step = %{
        "id" => "fetch",
        "plugin" => "request",
        "settings" => %{
          "method" => "GET",
          "url" => "https://backend.example/parts/AB-12",
          "proxy_user_id" => @user,
          "targets" => []
        }
      }

      cache(t, [stored(t, "part", %{implementation: [request_step]})])

      p = caller(t, %{before: [call("get", "part"), copy("read", output("get"), "X-Got")]})
      assert header(Runner.run_request(p, @request), "X-Got") == ~s({"part":"AB-12"})
    end
  end

  # ── case 4: Return ─────────────────────────────────────────────────────

  describe "case 4: Return names the result and ends the callee's flow" do
    test "from a step output; the steps after Return do not run", %{tenant: t} do
      cache(t, [
        stored(t, "part", %{
          implementation: [
            produce("canonical", "the part"),
            produce("other", "not this"),
            return_from(output("canonical")),
            set("after", "X-After-Return", "ran")
          ]
        })
      ])

      p = caller(t, %{before: [call("get", "part"), copy("read", output("get"), "X-Got")]})
      result = Runner.run_request(p, @request)

      assert header(result, "X-Got") == "the part"
      assert header(result, "X-After-Return") == nil
    end

    test "a value template, reading the inputs", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [return_value("part ${input.id}")]})])

      p =
        caller(t, %{
          before: [
            call("get", "part", [value("id", "AB-12")]),
            copy("read", output("get"), "X-Got")
          ]
        })

      assert header(Runner.run_request(p, @request), "X-Got") == "part AB-12"
    end

    test "Return in Before ends the callee before its After", %{tenant: t} do
      cache(t, [
        stored(t, "part", %{
          before: [return_value("early")],
          after: [set("after", "X-Callee-After", "ran")]
        })
      ])

      p = caller(t, %{before: [call("get", "part"), copy("read", output("get"), "X-Got")]})
      result = Runner.run_request(p, @request)

      assert header(result, "X-Got") == "early"
      assert header(result, "X-Callee-After") == nil
    end
  end

  # ── case 5: fresh step outputs per call ────────────────────────────────

  describe "case 5: each call starts with fresh step outputs" do
    test "the same callee called twice from one script does not see the first run's", %{
      tenant: t
    } do
      # `check` reads `mark`, which runs after it: in a fresh scope it is
      # never there when `check` runs.
      check = %{
        "id" => "check",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" =>
            ~s|return (req.headers["x-log"] or "") .. ((steps["mark"] and steps["mark"].body) and "seen" or "fresh") .. ","|,
          "targets" => [
            %{"output" => "body", "to" => %{"in" => "request_headers", "name" => "X-Log"}}
          ]
        }
      }

      cache(t, [stored(t, "part", %{implementation: [check, produce("mark", "m")]})])

      script = %{
        "id" => "twice",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|pipeline.call("part") pipeline.call("part") return req.headers["x-log"]|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
        }
      }

      result = Runner.run_request(caller(t, %{before: [script]}), @request)
      assert result.message.pipeline_vars["out"] == "fresh,fresh,"
    end
  end

  # ── case 8: a Call as the response ─────────────────────────────────────

  describe "case 8: a Call among the Implementation's own steps makes the response" do
    # The caller's request side and the end of the cascade, as the door runs
    # them: the response being made travels in the request.
    defp answer(caller) do
      {request, applied, _continue?} = Runner.cascade_step(caller, @request)
      {request, _applied} = Runner.finish_cascade(request, [applied])
      request.pipeline_result
    end

    # A Call whose result is the response: a To row to the response body.
    defp as_response(call),
      do:
        put_in(call, ["settings", "targets"], [
          %{"output" => "body", "to" => %{"in" => "response_body"}}
        ])

    test "with no To rows the result is only kept: the flow makes no response", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [return_value("part AB-12")]})])

      assert %{status: :error, error: %{type: "no_response"}} =
               quiet(fn -> answer(caller(t, %{implementation: [call("get", "part")]})) end)
    end

    test "a JSON result is the body, as application/json", %{tenant: t} do
      table = %{
        "id" => "canonical",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return {itemNumber = input.id, qty = 2}|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "unused"}}]
        }
      }

      cache(t, [stored(t, "part", %{implementation: [table]})])
      call = as_response(call("get", "part", [value("id", "AB-12")]))
      assert %{status: :respond, answer: answer} = answer(caller(t, %{implementation: [call]}))

      assert answer.status == 200
      assert Jason.decode!(answer.body) == %{"itemNumber" => "AB-12", "qty" => 2}
      assert answer.content_type == "application/json"
    end

    test "a JSON result made in the request's body phase is application/json", %{tenant: t} do
      table = %{
        "id" => "canonical",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return {size = #req.body}|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "unused"}}]
        }
      }

      cache(t, [stored(t, "part", %{implementation: [table]})])
      p = caller(t, %{implementation: [as_response(call("get", "part"))]})

      {request, _applied, _continue?} = Runner.cascade_step(p, @request)
      result = Runner.run_body([p], :request_body, "abc", "text/plain", Runner.exchange(request))

      assert %{body: ~s({"size":3}), headers: %{"Content-Type" => "application/json"}} =
               result.exchange.building
    end

    test "a JSON result replaces a Content-Type that is not JSON", %{tenant: t} do
      table = %{
        "id" => "canonical",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return {ok = true}|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "unused"}}]
        }
      }

      text_type = %{
        "id" => "text-type",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return "text/plain"|,
          "targets" => [
            %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "Content-Type"}}
          ]
        }
      }

      problem_type =
        put_in(text_type, ["settings", "source"], ~s|return "application/problem+json"|)

      cache(t, [stored(t, "part", %{implementation: [table]})])

      assert %{answer: %{content_type: "application/json"}} =
               answer(caller(t, %{implementation: [text_type, as_response(call("get", "part"))]}))

      assert %{answer: %{content_type: "application/problem+json"}} =
               answer(
                 caller(t, %{implementation: [problem_type, as_response(call("get", "part"))]})
               )
    end

    test "a text result is the body, with no Content-Type of its own", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [return_value("part AB-12")]})])
      call = as_response(call("get", "part"))
      assert %{status: :respond, answer: answer} = answer(caller(t, %{implementation: [call]}))

      assert answer.body == "part AB-12"
      assert answer.content_type == nil
    end
  end

  describe "case 5: the same Call step run again in one exchange" do
    test "a callee step that does not run the second time leaves nothing from the first", %{
      tenant: t
    } do
      # `seen` runs only when the input `mark` is 1; `report` copies its
      # output to a header.
      choice = %{
        "id" => "marked",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [
              %{"type" => "input", "name" => "mark", "operator" => "equals", "value" => "1"}
            ],
            "steps" => [produce("seen", "seen")]
          }
        ],
        "otherwise" => []
      }

      cache(t, [
        stored(t, "part", %{implementation: [choice, copy("report", output("seen"), "X-Seen")]})
      ])

      p =
        caller(t, %{
          before: [
            call("get", "part", [from("mark", %{"in" => "request_headers", "name" => "X-Mark"})])
          ]
        })

      first = Runner.run_request(p, %{@request | headers: %{"X-Mark" => "1"}})
      assert first.message.headers["X-Seen"] == "seen"

      # The request phase again on the same exchange (its state rides on
      # the request), as a provisional head phase is run again.
      again = %{first.message | headers: %{"X-Mark" => "0"}}
      second = Runner.run_request(p, again)
      assert second.message.headers["X-Seen"] in [nil, ""]
    end
  end

  describe "the result marks stay on the call lists" do
    # `with_call_results/1` marks the steps of `flow.call` as possible
    # results (`result?`, a Request's `keep_body?`); the flow's own sides
    # are prepared apart and must not carry them.
    test "the flow's own request and response sides are not marked" do
      prepared =
        Runner.prepare(%{
          before: [produce("first", "one")],
          implementation: [
            %{
              "id" => "fetch",
              "plugin" => "request",
              "settings" => %{
                "method" => "GET",
                "url" => "https://backend.example/x",
                "proxy_user_id" => @user,
                "targets" => []
              }
            }
          ],
          after: [produce("last", "two")]
        })

      own = prepared.flow.request ++ prepared.flow.response
      called = prepared.flow.call.request ++ prepared.flow.call.response

      assert own != [] and called != []
      refute Enum.any?(own, &Map.get(&1, :result?))
      refute Enum.any?(own, &(Map.get(&1.opts, :keep_body?) == true))
      assert Enum.all?(called, &(Map.get(&1, :result?) == true))
      assert Enum.any?(called, &(&1.plugin == "request" and &1.opts.keep_body? == true))
    end
  end

  # ── case 7: the callee fails ───────────────────────────────────────────

  describe "case 7: the callee's failure is the Call step's" do
    test "a Try around the Call catches it by its type", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [fail("part_down")]})])

      try = %{
        "type" => "try",
        "id" => "wrap",
        "steps" => [call("get", "part", [value("item_number", "AB-12")])],
        "catches" => [
          %{
            "errors" => ["part_down"],
            "steps" => [set("caught", "X-Caught", "${error.type}")]
          }
        ]
      }

      result = quiet(fn -> Runner.run_request(caller(t, %{before: [try]}), @request) end)

      assert result.status == :cont
      assert header(result, "X-Caught") == "part_down"
    end

    test "without a Try, the caller's On error handles it", %{tenant: t} do
      cache(t, [stored(t, "part", %{implementation: [fail("part_down")]})])

      handler = %{
        "id" => "shape",
        "plugin" => "respond",
        "settings" => %{"status" => 502, "body" => "${error.type} at ${error.step_id}"}
      }

      p =
        caller(t, %{
          before: [call("get", "part", [value("item_number", "AB-12")])],
          on_error: [handler]
        })

      result = quiet(fn -> Runner.run_request(p, @request) end)
      assert result.status == :error
      assert result.error.type == "part_down"

      {request, _applied} =
        quiet(fn -> Runner.finish_cascade(@request, [Runner.applied(p, result)]) end)

      assert %{status: :respond, answer: %{status: 502, body: "part_down at get"}} =
               request.pipeline_result
    end
  end
end
