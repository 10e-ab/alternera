defmodule Alternera.Pipelines.RunnerStepParcelTest do
  @moduledoc """
  A step in a task of its own is sent each part of the exchange once
  (`Pipelines.StepParcel`), and hands back what it changed. Nothing of that
  shows: a pipeline leaves the same exchange, the same variables and the
  same Changes records whether its steps run inline or each in a task.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner

  @request %{
    id: "exchange",
    method: "GET",
    host: "h",
    url: "http://h/orders?limit=5",
    path: "/orders",
    query_params: %{"limit" => "5"},
    headers: %{"accept" => "application/json", "x-customer" => "c-1"}
  }

  defp var(name), do: %{"in" => "vars", "name" => name}
  defp header(name), do: %{"in" => "request_headers", "name" => name}
  defp response_header(name), do: %{"in" => "response_headers", "name" => name}

  defp set(id, rows), do: %{"id" => id, "plugin" => "set", "settings" => %{"values" => rows}}

  defp rewrite(id, headers),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => headers}]}
    }

  defp pipeline(sections) do
    Map.merge(
      %{id: "p", name: "p", tenant_id: nil},
      Runner.prepare(sections, %{tenant_id: nil, pipeline_id: "p"})
    )
  end

  # Every step run as a `run_in_task: true` plugin's is.
  defp in_tasks(%{plugin: _, module: _} = step),
    do: Map.merge(step, %{run_in_task?: true, inline?: false})

  defp in_tasks(%{__struct__: _} = struct), do: struct
  defp in_tasks(%{} = map), do: Map.new(map, fn {key, value} -> {key, in_tasks(value)} end)
  defp in_tasks(list) when is_list(list), do: Enum.map(list, &in_tasks/1)
  defp in_tasks(other), do: other

  # What a step did, without what it cost.
  defp did(outcomes),
    do: Enum.map(outcomes, &Map.take(&1, [:id, :outcome, :summary, :vars, :written, :error]))

  # The time left is the run's own.
  defp untimed(message), do: put_in(message, [:pipeline_state, :budgets], nil)

  defp both(sections) do
    inline = pipeline(sections)
    tasks = in_tasks(inline)
    assert tasks != inline
    {inline, tasks}
  end

  test "writes of variables and headers, each reading the one before" do
    rows =
      [%{"to" => var("first"), "from" => header("x-customer")}] ++
        for(n <- 1..20, do: %{"to" => var("row_#{n}"), "value" => "${var.first} #{n}"}) ++
        [
          %{"to" => header("x-row"), "value" => "${var.row_20}"},
          %{"to" => var("first"), "value" => "written again"}
        ]

    {inline, tasks} =
      both(%{before: [set("rows", rows), rewrite("stamp", %{"X-First" => "${var.first}"})]})

    expected = Runner.run_request(inline, @request)
    result = Runner.run_request(tasks, @request)

    assert expected.status == :cont
    assert expected.message.pipeline_vars["row_20"] == "c-1 20"
    assert untimed(result.message) == untimed(expected.message)
    assert did(result.outcomes) == did(expected.outcomes)
    assert [%{written: [_ | _]} | _] = result.outcomes
  end

  test "a step that fails after the writes of another" do
    fail = %{
      "id" => "fail",
      "plugin" => "fail",
      "settings" => %{"type" => "no_part", "message" => "no ${var.a}"}
    }

    {inline, tasks} =
      both(%{before: [set("one", [%{"to" => var("a"), "value" => "1"}]), fail]})

    expected = Runner.run_request(inline, @request)
    result = Runner.run_request(tasks, @request)

    assert result.status == expected.status
    assert did(result.outcomes) == did(expected.outcomes)
  end

  test "the response phase, which reads the request and the variables too" do
    {inline, tasks} =
      both(%{
        before: [set("one", [%{"to" => var("a"), "value" => "1"}])],
        after: [
          set("two", [
            %{"to" => var("b"), "value" => "${var.a} ${path}"},
            %{"to" => var("etag"), "from" => response_header("etag")},
            %{"to" => response_header("x-out"), "value" => "${var.b} ${var.etag}"}
          ])
        ]
      })

    [expected, result] =
      for pipeline <- [inline, tasks] do
        request = Runner.run_request(pipeline, @request)
        exchange = Runner.exchange(request.message)
        response = %{status: 200, headers: %{"etag" => "abc"}}
        Runner.run_response([pipeline], response, exchange)
      end

    assert result.message == expected.message
    assert result.message.headers["x-out"] == "1 /orders abc"
    assert result.exchange.vars == expected.exchange.vars
  end
end
