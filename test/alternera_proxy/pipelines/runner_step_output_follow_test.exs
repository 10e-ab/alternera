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
        "implementation" => [%{"id" => "next", "plugin" => "continue"}]
      }

      assert {:error, [{:before, message}]} =
               FlowCheck.check(sections, %{})

      assert message =~ "before step stamp: reads the output of step shout"
      assert message =~ "runs on the head, before it"
    end
  end

  defp stringify(sections), do: Map.new(sections, fn {key, value} -> {to_string(key), value} end)
end
