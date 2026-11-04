defmodule AlterneraProxy.Pipelines.ChoiceTest do
  @moduledoc """
  A `choice` runs the first branch whose conditions hold, or `otherwise`,
  or nothing. The branch is decided when the choice is first reached and
  recorded in the exchange (`decisions`), so the body phase of the same
  section follows the head phase's branch.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  defp pipeline(sections) do
    Map.merge(%{id: "p", name: "p", tenant_id: "t"}, Runner.prepare(sections))
  end

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp set_var(name, value),
    do: %{
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "request_headers", "name" => value},
        "target" => %{"in" => "vars", "name" => name}
      }
    }

  defp append(text),
    do: %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => text}]}
    }

  defp header_is(name, value),
    do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}

  defp choice(branches, otherwise \\ nil) do
    %{
      "id" => "choice-1",
      "type" => "choice",
      "branches" =>
        Enum.map(branches, fn {cond, steps} -> %{"when" => cond, "steps" => steps} end)
    }
    |> then(fn node -> if otherwise, do: Map.put(node, "otherwise", otherwise), else: node end)
  end

  defp with_header(name, value), do: %{@request | headers: %{name => value}}

  test "only the first branch that holds runs" do
    p =
      pipeline(%{
        on_receive: [
          choice(
            [
              {[header_is("X-Type", "priority")], [set("X-Branch", "priority")]},
              {[header_is("X-Type", "priority")], [set("X-Branch", "second")]}
            ],
            [set("X-Branch", "otherwise")]
          )
        ]
      })

    result = Runner.run_request(p, with_header("X-Type", "priority"))
    assert result.message.headers["X-Branch"] == "priority"

    assert [
             %{id: "choice-1", type: :choice, outcome: :branched, branch: 0},
             %{path: "on_receive/0/branch:0/0", outcome: :applied}
           ] = result.outcomes
  end

  test "the taken branch's name is recorded: its description, else its id" do
    named = fn branch_fields ->
      node = choice([{[header_is("X-Type", "priority")], [set("X-Branch", "priority")]}])
      node = update_in(node, ["branches", Access.at(0)], &Map.merge(&1, branch_fields))

      result =
        Runner.run_request(pipeline(%{on_receive: [node]}), with_header("X-Type", "priority"))

      [%{outcome: :branched, branch: 0} = entry | _] = result.outcomes
      entry.branch_name
    end

    assert named.(%{"id" => "prio", "description" => "Priority customers"}) ==
             "Priority customers"

    assert named.(%{"id" => "prio"}) == "prio"
    assert named.(%{}) == nil
  end

  test "otherwise runs when no branch holds" do
    p =
      pipeline(%{
        on_receive: [
          choice([{[header_is("X-Type", "priority")], [set("X-Branch", "priority")]}], [
            set("X-Branch", "otherwise")
          ])
        ]
      })

    result = Runner.run_request(p, @request)
    assert result.message.headers["X-Branch"] == "otherwise"
    assert [%{branch: "otherwise"}, %{path: "on_receive/0/otherwise/0"}] = result.outcomes
  end

  test "no branch and no otherwise: nothing runs and the steps after the choice do" do
    p =
      pipeline(%{
        on_receive: [
          choice([{[header_is("X-Type", "priority")], [set("X-Branch", "priority")]}]),
          set("X-After", "1")
        ]
      })

    result = Runner.run_request(p, @request)
    refute Map.has_key?(result.message.headers, "X-Branch")
    assert result.message.headers["X-After"] == "1"
    assert [%{outcome: :branched, branch: nil}, %{outcome: :applied}] = result.outcomes
  end

  test "a branch on a variable an earlier step set" do
    var_is = %{"type" => "var", "name" => "kind", "operator" => "equals", "value" => "gold"}

    p =
      pipeline(%{
        on_receive: [
          set_var("kind", "X-Kind"),
          choice([{[var_is], [set("X-Branch", "gold")]}], [set("X-Branch", "other")])
        ]
      })

    assert Runner.run_request(p, with_header("X-Kind", "gold")).message.headers["X-Branch"] ==
             "gold"

    assert Runner.run_request(p, with_header("X-Kind", "lead")).message.headers["X-Branch"] ==
             "other"
  end

  test "a branch on a path inside a variable" do
    tier_is = %{
      "type" => "var",
      "name" => "order",
      "path" => "customer.tier",
      "operator" => "equals",
      "value" => "gold"
    }

    p =
      pipeline(%{
        on_receive: [
          set_var("order", "X-Order"),
          choice([{[tier_is], [set("X-Branch", "gold")]}], [set("X-Branch", "other")])
        ]
      })

    # The variable holds the header's text: a path reads it as JSON.
    gold = with_header("X-Order", ~s({"customer":{"tier":"gold"}}))
    lead = with_header("X-Order", ~s({"customer":{"tier":"lead"}}))
    assert Runner.run_request(p, gold).message.headers["X-Branch"] == "gold"
    assert Runner.run_request(p, lead).message.headers["X-Branch"] == "other"

    assert Runner.run_request(p, with_header("X-Order", "not json")).message.headers["X-Branch"] ==
             "other"
  end

  test "the head phase's decision is followed in the body phase" do
    p =
      pipeline(%{
        on_receive: [
          choice([
            {[header_is("X-Type", "a")], [set("X-Branch", "a"), append("A")]},
            {[], [append("B")]}
          ])
        ]
      })

    result = Runner.run_request(p, with_header("X-Type", "a"))
    assert result.message.headers["X-Branch"] == "a"

    # The codec builds the exchange from the request; then the header changes
    # nothing: the recorded decision stands.
    exchange = Runner.exchange(%{result.message | headers: %{"X-Type" => "b"}})
    body = Runner.run_body([p], :request_body, "x", nil, exchange)
    assert body.body == "xA"
  end

  test "a choice reached first in the body phase decides there" do
    p =
      pipeline(%{
        on_receive: [choice([{[header_is("X-Type", "a")], [append("A")]}], [append("O")])]
      })

    exchange = Runner.exchange(with_header("X-Type", "a"))
    assert Runner.run_body([p], :request_body, "x", nil, exchange).body == "xA"
  end

  describe "a choice after a body step waits for the body" do
    defp validate_continue,
      do: %{
        "plugin" => "validate",
        "settings" => %{
          "schema" => %{"type" => "object", "required" => ["sku"]},
          "on_invalid" => "continue",
          "targets" => [%{"output" => "valid", "to" => %{"in" => "vars", "name" => "ok"}}]
        }
      }

    defp invalid,
      do: %{"type" => "var", "name" => "ok", "operator" => "equals", "value" => "false"}

    defp respond(status),
      do: %{"plugin" => "respond", "settings" => %{"status" => status, "body" => "x"}}

    defp request_then_body(pipeline, body) do
      head = Runner.run_request(pipeline, @request)
      {head, Runner.run_body([pipeline], :request_body, body, nil, Runner.exchange(head.message))}
    end

    test "the head phase passes it; the body phase decides it on what the body step wrote" do
      p = pipeline(%{on_receive: [validate_continue(), choice([{[invalid()], [respond(422)]}])]})
      assert [%{waits?: true}] = Enum.filter(p.flow.request, &match?(%{type: :choice}, &1))

      {head, bad} = request_then_body(p, ~s({"qty":1}))
      assert head.status == :cont
      refute Enum.any?(head.outcomes, &match?(%{type: :choice}, &1))
      assert bad.status == :respond
      assert bad.answer.status == 422

      assert Enum.any?(
               List.flatten(bad.outcomes),
               &match?(%{type: :choice, outcome: :branched, branch: 0}, &1)
             )

      {_head, good} = request_then_body(p, ~s({"sku":"a"}))
      assert good.status == :cont
    end

    test "a choice with no body step before it is decided on the head, as before" do
      p = pipeline(%{on_receive: [choice([{[header_is("X-Type", "a")], [set("X-B", "a")]}])]})
      assert [%{waits?: false}] = p.flow.request
      assert Runner.run_request(p, with_header("X-Type", "a")).message.headers["X-B"] == "a"
    end

    test "a head-only step inside a waiting choice is recorded skipped with the reason" do
      p =
        pipeline(%{on_receive: [validate_continue(), choice([{[invalid()], [set("X-B", "a")]}])]})

      {_head, body} = request_then_body(p, ~s({"qty":1}))
      reason = Runner.stranded_reason()

      assert Enum.any?(
               List.flatten(body.outcomes),
               &match?(%{outcome: :skipped, summary: %{reason: ^reason}}, &1)
             )
    end

    test "the body runs without being held for it, and never streams past it" do
      p = pipeline(%{on_receive: [validate_continue(), choice([{[invalid()], [respond(422)]}])]})
      assert Runner.runs_unheld?([p], :request_body)

      assert {:hold, "a choice waits for the body"} =
               Runner.plan_body([p], :request_body, Runner.exchange(@request))
    end

    test "in On error a choice never waits" do
      p =
        pipeline(%{
          on_receive: [],
          on_error: [validate_continue(), choice([{[invalid()], [respond(422)]}])]
        })

      assert [%{type: :choice, waits?: false}] =
               Enum.filter(p.on_error.request, &match?(%{type: :choice}, &1))
    end
  end

  test "a disabled choice skips everything in it" do
    node = choice([{[], [set("X-Branch", "a")]}]) |> Map.put("enabled", false)
    result = Runner.run_request(pipeline(%{on_receive: [node, set("X-After", "1")]}), @request)

    refute Map.has_key?(result.message.headers, "X-Branch")
    assert [%{type: :choice, outcome: :disabled}, %{outcome: :applied}] = result.outcomes
  end

  test "containers nest" do
    inner =
      choice([{[header_is("X-Type", "a")], [set("X-Inner", "a")]}]) |> Map.put("id", "inner")

    outer = choice([{[], [inner]}]) |> Map.put("id", "outer")

    result = Runner.run_request(pipeline(%{on_receive: [outer]}), with_header("X-Type", "a"))
    assert result.message.headers["X-Inner"] == "a"

    assert Enum.map(result.outcomes, & &1.path) == [
             "on_receive/0",
             "on_receive/0/branch:0/0",
             "on_receive/0/branch:0/0/branch:0/0"
           ]
  end

  test "a response_status branch in On send" do
    five = %{"type" => "response_status", "operator" => "class", "value" => "5xx"}
    p = pipeline(%{on_send: [choice([{[five], [set("X-Error", "yes")]}])]})

    assert Runner.run_response([p], %{status: 503, headers: %{}}).message.headers["X-Error"] ==
             "yes"

    refute Map.has_key?(
             Runner.run_response([p], %{status: 200, headers: %{}}).message.headers,
             "X-Error"
           )
  end

  test "response_status operators" do
    p = fn op, value ->
      pipeline(%{
        on_send: [
          choice([
            {[%{"type" => "response_status", "operator" => op, "value" => value}],
             [set("X", "y")]}
          ])
        ]
      })
    end

    holds? = fn pipeline, status ->
      Runner.run_response([pipeline], %{status: status, headers: %{}}).message.headers["X"] == "y"
    end

    assert holds?.(p.("equals", "404"), 404)
    refute holds?.(p.("equals", "404"), 405)
    assert holds?.(p.("in_list", "400, 404"), 404)
    assert holds?.(p.("range", "500-599"), 502)
    refute holds?.(p.("range", "500-599"), 499)
  end

  test "a response_header branch reads the response's headers, a header branch the request's" do
    xml = %{
      "type" => "response_header",
      "name" => "content-type",
      "operator" => "contains",
      "value" => "xml"
    }

    request_xml = %{
      "type" => "header",
      "name" => "content-type",
      "operator" => "contains",
      "value" => "xml"
    }

    p =
      pipeline(%{
        on_send: [
          choice([{[xml], [set("X-Response", "xml")]}]),
          %{
            "id" => "choice-2",
            "type" => "choice",
            "branches" => [%{"when" => [request_xml], "steps" => [set("X-Request", "xml")]}]
          }
        ]
      })

    headers =
      Runner.run_response([p], %{status: 200, headers: %{"Content-Type" => "application/xml"}}).message.headers

    assert headers["X-Response"] == "xml"
    # The request (`@request`) has no Content-Type: a header condition reads it, not the response.
    refute Map.has_key?(headers, "X-Request")

    refute Map.has_key?(
             Runner.run_response([p], %{status: 200, headers: %{"content-type" => "text/plain"}}).message.headers,
             "X-Response"
           )
  end

  test "an error condition reads a value the failed step's To rows selected" do
    error =
      Error.new("http_status", "the call answered 404", outputs: %{"st" => 404})

    holds? = fn condition ->
      Matcher.node_matches?([condition], %{error: error, vars: %{}})
    end

    on = %{"type" => "error", "name" => "outputs", "key" => "st", "operator" => "equals"}
    assert holds?.(Map.put(on, "value", "404"))
    refute holds?.(Map.put(on, "value", "200"))
    refute holds?.(on |> Map.put("key", "other") |> Map.put("operator", "exists"))
  end

  test "an error condition on cause reads the error an On error was handling, at its path" do
    cause =
      Error.new("http_status", "the call answered 429",
        response: %{"status" => 429},
        step: %{"id" => "fetch"}
      )

    error = %{Error.new("step_failed", "the handler failed", step_id: "notify") | cause: cause}

    holds? = fn error, condition ->
      Matcher.node_matches?([condition], %{error: error, vars: %{}})
    end

    on = %{"type" => "error", "name" => "cause", "operator" => "equals"}

    assert holds?.(error, on |> Map.put("path", "type") |> Map.put("value", "http_status"))
    refute holds?.(error, on |> Map.put("path", "type") |> Map.put("value", "step_failed"))
    assert holds?.(error, on |> Map.put("path", "response.status") |> Map.put("value", "429"))
    assert holds?.(error, on |> Map.put("path", "step.id") |> Map.put("value", "fetch"))

    exists = %{"type" => "error", "name" => "cause", "operator" => "exists"}
    assert holds?.(error, exists)
    refute holds?.(cause, exists)
    refute holds?.(cause, on |> Map.put("path", "type") |> Map.put("value", "http_status"))
  end

  test "an error condition on a name no error has never holds" do
    error = Error.new("teapot", "short and stout")

    condition = %{
      "type" => "error",
      "name" => "moon",
      "operator" => "equals",
      "value" => "teapot"
    }

    refute Matcher.node_matches?([condition], %{error: error, vars: %{}})
  end

  test "an error condition with no name reads the type" do
    error = Error.new("teapot", "short and stout")
    condition = %{"type" => "error", "operator" => "equals", "value" => "teapot"}

    assert Matcher.node_matches?([condition], %{error: error, vars: %{}})
  end

  test "response_header operators" do
    p = fn op, value ->
      pipeline(%{
        on_send: [
          choice([
            {[
               %{
                 "type" => "response_header",
                 "name" => "X-Tier",
                 "operator" => op,
                 "value" => value
               }
             ], [set("X", "y")]}
          ])
        ]
      })
    end

    holds? = fn pipeline, headers ->
      Runner.run_response([pipeline], %{status: 200, headers: headers}).message.headers["X"] ==
        "y"
    end

    assert holds?.(p.("equals", "gold"), %{"x-tier" => "gold"})
    refute holds?.(p.("equals", "gold"), %{"x-tier" => "lead"})
    assert holds?.(p.("not_equals", "gold"), %{})
    assert holds?.(p.("exists", nil), %{"X-TIER" => "lead"})
    refute holds?.(p.("exists", nil), %{})
    assert holds?.(p.("regex", "^go"), %{"x-tier" => "gold"})
    # A header sent twice reads as its values joined with ", ".
    assert holds?.(p.("equals", "a, b"), %{"x-tier" => ["a", "b"]})
  end
end
