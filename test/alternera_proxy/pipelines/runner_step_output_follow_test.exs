defmodule AlterneraProxy.Pipelines.RunnerStepOutputFollowTest do
  @moduledoc """
  Three rules that let a pipeline pass values between its steps without
  variables:

    * a step that reads a body step's output and writes the response of an
      Implementation of own steps runs after that step, in the body phase,
      not before it on the head;
    * a Script with an empty To list writes nothing and only keeps what it
      returned and set in `outputs`, as a Request or a Call does;
    * a Script that returns nothing keeps what it set in `outputs`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner

  @request %{
    id: "exch-1",
    method: "POST",
    host: "api.test",
    url: "http://api.test/translate",
    path: "/translate",
    headers: %{"content-type" => "text/plain"}
  }

  defp pipeline(id, sections) do
    %{id: id, name: id, tenant_id: "t", priority: 100}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id, pipeline_name: id}))
  end

  defp script(id, source, settings \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, settings)
    }

  defp keep_only(id, source), do: script(id, source, %{"targets" => []})

  defp needs(pipeline, id) do
    pipeline.flow.request
    |> Node.steps_in()
    |> Enum.find(&(&1.id == id))
    |> Map.fetch!(:needs)
  end

  describe "a step that reads a variable keeps its place in the list" do
    defp var_choice do
      %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [
              %{"type" => "var", "name" => "who", "operator" => "equals", "value" => "a"}
            ],
            "steps" => [
              script("picked", ~s|return "branch"|, %{
                "target" => %{"in" => "vars", "name" => "seen"}
              })
            ]
          }
        ]
      }
    end

    test "after a choice that waits for the body it runs after the choice, on a GET too" do
      p =
        pipeline("P", %{
          implementation: [
            script("who", ~s|return "a"|, %{"target" => %{"in" => "vars", "name" => "who"}}),
            keep_only("shout", "return string.upper(req.body)"),
            var_choice(),
            script("answer", ~s|return "seen " .. tostring(vars.seen)|)
          ]
        })

      assert needs(p, "answer") == [:request_body]

      get = %{@request | method: "GET"}
      {request, applied, false} = Runner.cascade_step(p, get)
      assert Runner.runs_unheld?([applied], :request_body, bodiless: true)

      result =
        Runner.run_body([applied], :request_body, "", nil, Runner.exchange(request),
          unheld: "no body",
          bodiless: true
        )

      assert %{status: :respond, answer: %{body: "seen branch"}} = Runner.stop(result.exchange)
    end

    test "after a body step it runs after it, though it reads only what the head wrote" do
      p =
        pipeline("P", %{
          implementation: [
            script("who", ~s|return "a"|, %{"target" => %{"in" => "vars", "name" => "who"}}),
            keep_only("shout", "return string.upper(req.body)"),
            script("reader", ~s|return vars.who|, %{
              "target" => %{"in" => "vars", "name" => "copy"}
            })
          ]
        })

      assert needs(p, "who") == [:request]
      assert needs(p, "reader") == [:request_body]
    end

    test "one whose variable the pivot reads stays on the head, where the pivot is dialed" do
      p =
        pipeline("P", %{
          before: [
            keep_only("shout", "return string.upper(req.body)"),
            script("backend", ~s|return "b"|, %{
              "target" => %{"in" => "vars", "name" => "backend"}
            }),
            script("other", ~s|return "c"|, %{"target" => %{"in" => "vars", "name" => "other"}})
          ],
          implementation: [
            %{
              "id" => "up",
              "plugin" => "upstream",
              "settings" => %{"url" => "http://${var.backend}/"}
            }
          ]
        })

      assert needs(p, "backend") == [:request]
      assert needs(p, "other") == [:request_body]
    end

    test "a variable a body step wrote brings its reader after that step" do
      p =
        pipeline("P", %{
          implementation: [
            script("shout", "return string.upper(req.body)", %{
              "target" => %{"in" => "vars", "name" => "loud"}
            }),
            script("reader", ~s|return vars.loud|, %{
              "target" => %{"in" => "vars", "name" => "copy"}
            })
          ]
        })

      assert needs(p, "reader") == [:request_body]
    end

    test "a Set that reads a variable a body step wrote runs after that step" do
      set_from = fn id, row ->
        %{"id" => id, "plugin" => "set", "settings" => %{"values" => [row]}}
      end

      to = %{"in" => "vars", "name" => "copy"}

      p =
        pipeline("P", %{
          implementation: [
            script("late", ~s|return req.body|, %{"target" => %{"in" => "vars", "name" => "late"}}),
            set_from.("from", %{"from" => %{"in" => "vars", "name" => "late"}, "to" => to}),
            set_from.("value", %{"value" => "${var.late}", "to" => to}),
            script("answer", ~s|return vars.copy|)
          ]
        })

      assert needs(p, "from") == [:request_body]
      assert needs(p, "value") == [:request_body]
    end

    test "with no body step before it, it stays on the head" do
      p =
        pipeline("P", %{
          implementation: [
            script("who", ~s|return "a"|, %{"target" => %{"in" => "vars", "name" => "who"}}),
            script("answer", ~s|return vars.who|)
          ]
        })

      assert needs(p, "answer") == [:request]
    end
  end

  describe "a step that writes the response follows the body step it reads" do
    test "it runs in the request body phase, after that step, and makes the answer" do
      p =
        pipeline("P", %{
          implementation: [
            keep_only("shout", "return string.upper(req.body)"),
            script("canon", ~s|return "got " .. steps.shout.body|)
          ]
        })

      assert needs(p, "shout") == [:request_body]
      assert needs(p, "canon") == [:request_body]

      {request, applied, false} = Runner.cascade_step(p, @request)

      result =
        Runner.run_body([applied], :request_body, "hello", "text/plain", Runner.exchange(request))

      assert %{status: :respond, answer: %{body: "got HELLO"}} = Runner.stop(result.exchange)
    end

    test "inside a choice that waits for the body it is not stranded" do
      choice = %{
        "id" => "route",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [%{"type" => "header", "name" => "X-Fail", "operator" => "exists"}],
            "steps" => [
              %{
                "id" => "deny",
                "plugin" => "fail",
                "settings" => %{"type" => "bad_request", "status" => 400}
              }
            ]
          }
        ],
        "otherwise" => [script("canon", ~s|return "got " .. steps.shout.body|)]
      }

      sections = %{implementation: [keep_only("shout", "return string.upper(req.body)"), choice]}

      assert {:ok, _assigned} = FlowCheck.check(stringify(sections), %{})
      assert needs(pipeline("P", sections), "canon") == [:request_body]
    end
  end

  describe "a Script with an empty To list" do
    test "writes nothing and keeps its result for the steps after it" do
      p =
        pipeline("P", %{
          implementation: [
            keep_only("make", ~s|return "kept"|),
            script("canon", ~s|return "saw " .. steps.make.body|)
          ]
        })

      {request, applied, false} = Runner.cascade_step(p, %{@request | method: "GET"})
      {request, _applied} = Runner.finish_cascade(request, [applied])
      assert %{status: :respond, answer: %{body: "saw kept"}} = request.pipeline_result
    end

    test "makes no response on its own: the save warns about the Implementation" do
      assert {:ok, _assigned, [warning]} =
               FlowCheck.check_with_warnings(
                 %{"implementation" => [keep_only("make", ~s|return "kept"|)]},
                 %{}
               )

      assert warning =~ "no step that makes a response"
    end
  end

  describe "a Script that returns nothing" do
    test "keeps what it set in outputs" do
      p =
        pipeline("P", %{
          implementation: [
            script("check", "outputs.reject = 415\nreturn nil", %{"targets" => []}),
            script("canon", ~s|return "status " .. tostring(steps.check.outputs.reject)|)
          ]
        })

      {request, applied, false} = Runner.cascade_step(p, %{@request | method: "GET"})
      {request, _applied} = Runner.finish_cascade(request, [applied])

      assert %{status: :respond, answer: %{body: "status 415"}} = request.pipeline_result
    end
  end

  describe "the save refuses a head step that would read a body step's output too early" do
    test "a Before step writing a request header from a body step's output" do
      sections = %{
        "before" => [
          keep_only("shout", "return string.upper(req.body)"),
          script("stamp", "return steps.shout.body", %{
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "request_headers", "name" => "x-shout"}}
            ]
          })
        ],
        "implementation" => [%{"id" => "next", "type" => "continue"}]
      }

      assert {:error, [{:before, message}]} =
               FlowCheck.check(sections, %{})

      assert message =~ "before step stamp: reads the output of step shout"
      assert message =~ "runs on the head, before it"
    end
  end

  defp stringify(sections), do: Map.new(sections, fn {key, value} -> {to_string(key), value} end)
end
