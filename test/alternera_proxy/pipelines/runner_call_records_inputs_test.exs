defmodule AlterneraProxy.Pipelines.RunnerCallRecordsInputsTest do
  @moduledoc """
  A Call step's outcome records the inputs it gave the called pipeline,
  after binding (spec 059 FR-009, plan D-10): the preview of a callable
  pipeline starts its fields from them. The execution record keeps them as
  it keeps a step's variables: a large value cut (`StepVars.cut/1`), and
  redacted like the variables when the execution is recorded.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.StepOutcomes
  alias AlterneraProxy.Pipelines.StepVars

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp greeting(tenant, parameters) do
    %{
      id: "greeting",
      name: "greeting",
      tenant_id: tenant,
      parameters: parameters,
      before: [],
      implementation: [
        %{
          "id" => "hello",
          "plugin" => "return",
          "settings" => %{"value" => "Hello ${input.name}"}
        }
      ],
      after: [],
      on_error: []
    }
  end

  defp caller(tenant, inputs) do
    sections = %{
      before: [
        %{
          "id" => "greet",
          "plugin" => "call",
          "settings" => %{"pipeline_id" => "greeting", "inputs" => inputs, "targets" => []}
        }
      ]
    }

    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "caller"}))
  end

  defp call_outcome(result) do
    result.outcomes |> List.flatten() |> Enum.find(&(Map.get(&1, :plugin) == "call"))
  end

  test "the Call's outcome holds the bound inputs, defaults filled", %{tenant: t} do
    cache(t, [
      greeting(t, [
        %{"name" => "name", "required" => true},
        %{"name" => "lang", "default" => "en"}
      ])
    ])

    result = Runner.run_request(caller(t, [%{"name" => "name", "value" => "ada"}]), @request)

    assert call_outcome(result).inputs == %{"name" => "ada", "lang" => "en"}
  end

  test "a callee with no declaration records the inputs as passed", %{tenant: t} do
    cache(t, [greeting(t, [])])

    result = Runner.run_request(caller(t, [%{"name" => "name", "value" => "ada"}]), @request)

    assert call_outcome(result).inputs == %{"name" => "ada"}
  end

  test "a call with no inputs records none", %{tenant: t} do
    cache(t, [greeting(t, [])])

    result = Runner.run_request(caller(t, []), @request)

    assert Map.get(call_outcome(result), :inputs) in [nil, %{}]
  end

  test "the record cuts a large input as it cuts a variable" do
    big = String.duplicate("x", StepVars.recorded_bytes() + 10)

    summary =
      StepOutcomes.summary(%{
        plugin: "call",
        outcome: :called,
        inputs: %{"blob" => big, "small" => "s"}
      })

    assert summary.inputs["small"] == "s"
    assert %{"$cut" => true} = summary.inputs["blob"]
  end

  test "the Call's outcome holds the request the call found, a header a step set before it",
       %{tenant: t} do
    cache(t, [greeting(t, [])])

    set = %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Tenant" => "t1"}}]}
    }

    caller = caller(t, [%{"name" => "name", "value" => "ada"}])

    caller =
      Map.merge(
        caller,
        Runner.prepare(
          %{before: [set | caller_steps()]},
          %{tenant_id: t, pipeline_id: "caller"}
        )
      )

    outcome = call_outcome(Runner.run_request(caller, @request))

    assert %{method: "GET", url: "http://h/", headers: %{"X-Tenant" => "t1"}} =
             outcome.call_request

    refute Map.has_key?(outcome, :call_context)
  end

  test "the record redacts the request and context a call found, and its called row's" do
    request = %{
      method: "GET",
      url: "http://h/?token=abc",
      headers: %{"authorization" => "Bearer s"}
    }

    context = %{"password" => "hunter2", "name" => "ada"}

    scope = %AlterneraProxy.DataRedactor.Scope{
      tenant_id: nil,
      headers: ["authorization"],
      query_params: ["token"]
    }

    %{steps: [entry], called_by: called_by} =
      StepVars.redact_summary(
        %{
          steps: [
            %{
              plugin: "call",
              vars: context,
              inputs: context,
              context: context,
              call_request: request,
              call_context: context
            }
          ],
          called_by: %{inputs: context, request: request, context: context}
        },
        scope
      )

    for shown <- [entry.call_request, called_by.request] do
      assert shown.headers["authorization"] == "[REDACTED]"
      refute shown.url =~ "abc"
    end

    # Context as a step's context writes are, inputs as its inputs.
    assert entry.call_context == entry.context
    assert called_by.context == entry.context
    assert called_by.inputs == entry.inputs
  end

  defp caller_steps do
    [
      %{
        "id" => "greet",
        "plugin" => "call",
        "settings" => %{
          "pipeline_id" => "greeting",
          "inputs" => [%{"name" => "name", "value" => "ada"}],
          "targets" => []
        }
      }
    ]
  end

  test "the record redacts the inputs as it redacts the variables" do
    values = %{"password" => "hunter2", "token" => "abc", "name" => "ada"}

    %{steps: [entry]} =
      StepVars.redact_summary(
        %{steps: [%{plugin: "call", vars: values, inputs: values}]},
        nil
      )

    assert entry.inputs == entry.vars
  end
end
