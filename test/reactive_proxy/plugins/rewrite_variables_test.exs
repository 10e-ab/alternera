defmodule ReactiveProxy.Plugins.RewriteVariablesTest do
  @moduledoc """
  `${var.<name>}` in a Rewrite value: the exchange variable, set by an
  earlier step, on the request (where the variables ride on the request)
  and on the response (from the exchange view, asked for only by a step
  whose values name one). A JSON value is written as JSON text, a variable
  no step set as nothing.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Plugins.Rewrite
  alias ReactiveProxy.Proxy.HttpUtils

  defp rewrite(direction, set),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => direction,
        "rewrites" => [%{"type" => "headers", "set" => set}]
      }
    }

  defp pipeline(steps), do: %{id: "p", name: "r", tenant_id: nil, steps: Runner.prepare(steps)}

  test "resolve_variables/2 reads the exchange's variables" do
    data = %{pipeline_vars: %{"user" => "ann", "ids" => [1, 2]}}

    assert HttpUtils.resolve_variables("u=${var.user};${var.ids};${var.none}", data) ==
             "u=ann;[1,2];"

    assert HttpUtils.resolve_variables("${var.user}", %{}) == ""
  end

  test "on the request, a variable an earlier step set" do
    p = pipeline([rewrite("request", %{"X-User" => "${var.user}"})])
    request = %{headers: %{}, pipeline_vars: %{"user" => "ann"}}

    {request, _, _} = Runner.run_request(p, request)
    assert request.headers["X-User"] == "ann"
  end

  test "on the response, from the exchange" do
    p = pipeline([rewrite("response", %{"X-Trace" => "t=${var.trace}"})])
    exchange = %{Runner.exchange(%{headers: %{}}) | vars: %{"trace" => "t-1"}}

    {response, _, _} = Runner.run_response([p], %{status: 200, headers: %{}}, exchange)
    assert response.headers["X-Trace"] == "t=t-1"
    refute Map.has_key?(response, :pipeline_vars)
  end

  test "only a response step whose values name a variable asks for the exchange" do
    {:ok, plain} = Rewrite.init(rewrite("response", %{"X-A" => "1"})["settings"])
    {:ok, named} = Rewrite.init(rewrite("response", %{"X-A" => "${var.a}"})["settings"])
    {:ok, request} = Rewrite.init(rewrite("request", %{"X-A" => "${var.a}"})["settings"])

    refute Rewrite.exchange?(plain)
    assert Rewrite.exchange?(named)
    refute Rewrite.exchange?(request)
  end
end
