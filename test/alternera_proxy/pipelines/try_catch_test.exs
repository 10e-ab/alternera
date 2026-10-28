defmodule AlterneraProxy.Pipelines.TryCatchTest do
  @moduledoc """
  A `try` runs its steps; a failure in them runs the first catch whose
  error types and conditions match, in the phase the failure happened in.
  A catch that does not answer ends in `continue` (the steps after the try
  run) or `propagate` (the error goes on). A catch's own failure goes to
  the enclosing try, never to a sibling catch.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  defp pipeline(sections),
    do: Map.merge(%{id: "p", name: "p", tenant_id: "t"}, Runner.prepare(sections))

  defp run(on_receive, request \\ @request) do
    {result, _log} =
      with_log(fn -> Runner.run_request(pipeline(%{on_receive: on_receive}), request) end)

    result
  end

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp set_from_error(name, field),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{
        "rewrites" => [%{"type" => "headers", "set" => %{name => "${error.#{field}}"}}]
      }
    }

  defp fail(type, extra \\ %{}),
    do: %{
      "plugin" => "fail",
      "settings" => Map.merge(%{"type" => type, "message" => "it broke"}, extra)
    }

  defp respond(status),
    do: %{"plugin" => "respond", "settings" => %{"status" => status, "body" => "caught"}}

  defp try_node(steps, catches, id \\ "try-1"),
    do: %{"id" => id, "type" => "try", "steps" => steps, "catches" => catches}

  defp catch_node(steps, then, opts \\ []) do
    %{"steps" => steps, "then" => then}
    |> then(fn c -> if opts[:errors], do: Map.put(c, "errors", opts[:errors]), else: c end)
    |> then(fn c -> if opts[:when], do: Map.put(c, "when", opts[:when]), else: c end)
  end

  test "a catch by type runs, and continue resumes after the try" do
    result =
      run([
        try_node([fail("quota"), set("X-Never", "1")], [
          catch_node([set("X-Caught", "1")], "continue", errors: ["quota"])
        ]),
        set("X-After", "1")
      ])

    assert result.status == :cont
    assert result.message.headers["X-Caught"] == "1"
    assert result.message.headers["X-After"] == "1"
    refute Map.has_key?(result.message.headers, "X-Never")

    assert Enum.any?(
             result.outcomes,
             &match?(%{type: :try, outcome: :caught, caught: %{catch: 0, type: "quota"}}, &1)
           )
  end

  test "a catch whose types do not include the error does not run; the error propagates" do
    result =
      run([
        try_node([fail("quota")], [
          catch_node([set("X-Caught", "1")], "continue", errors: ["timeout"])
        ])
      ])

    assert result.status == :error
    assert result.error.type == "quota"
    refute Map.has_key?(result.message.headers, "X-Caught")
  end

  test "a catch by condition" do
    holds = %{
      "type" => "header",
      "name" => "X-Mode",
      "operator" => "equals",
      "value" => "lenient"
    }

    node =
      try_node([fail("quota")], [catch_node([set("X-Caught", "1")], "continue", when: [holds])])

    assert run([node], %{@request | headers: %{"X-Mode" => "lenient"}}).status == :cont
    assert run([node]).status == :error
  end

  test "a catch by type and condition; a condition on the error" do
    on_error = %{
      "type" => "error",
      "name" => "message",
      "operator" => "contains",
      "value" => "broke"
    }

    node =
      try_node([fail("quota")], [
        catch_node([set("X-Caught", "1")], "continue", errors: ["quota"], when: [on_error])
      ])

    assert run([node]).message.headers["X-Caught"] == "1"
  end

  test "a catch with no types and no conditions catches everything" do
    assert run([try_node([fail("anything")], [catch_node([], "continue")])]).status == :cont
  end

  test "the first matching catch wins" do
    result =
      run([
        try_node([fail("quota")], [
          catch_node([set("X-Catch", "first")], "continue", errors: ["quota"]),
          catch_node([set("X-Catch", "second")], "continue")
        ])
      ])

    assert result.message.headers["X-Catch"] == "first"
  end

  test "propagate re-raises the original error after the catch's steps" do
    result =
      run([
        try_node([fail("quota")], [catch_node([set("X-Caught", "1")], "propagate")]),
        set("X-After", "1")
      ])

    assert result.status == :error
    assert result.error.type == "quota"
    refute Map.has_key?(result.message.headers, "X-After")
  end

  test "a Respond in the catch answers" do
    result =
      run([
        try_node([fail("quota")], [catch_node([respond(429)], "continue")]),
        set("X-After", "1")
      ])

    assert result.status == :respond
    assert result.answer.status == 429
    assert result.answer.body == "caught"
  end

  test "a failing catch step goes to the enclosing try, never to a sibling catch" do
    inner =
      try_node(
        [fail("first")],
        [
          catch_node([fail("second")], "continue", errors: ["first"]),
          catch_node([set("X-Sibling", "1")], "continue", errors: ["second"])
        ],
        "inner"
      )

    outer =
      try_node(
        [inner],
        [catch_node([set("X-Outer", "1")], "continue", errors: ["second"])],
        "outer"
      )

    result = run([outer])
    assert result.status == :cont
    assert result.message.headers["X-Outer"] == "1"
    refute Map.has_key?(result.message.headers, "X-Sibling")
  end

  test "error.* is readable in the catch, and only there" do
    result =
      run([
        try_node([fail("quota", %{"status" => 429})], [
          catch_node(
            [
              set_from_error("X-Type", "type"),
              set_from_error("X-Status", "status"),
              set_from_error("X-Message", "message")
            ],
            "continue"
          )
        ]),
        set_from_error("X-Outside", "type")
      ])

    assert result.message.headers["X-Type"] == "quota"
    assert result.message.headers["X-Status"] == "429"
    assert result.message.headers["X-Message"] == "it broke"
    assert result.message.headers["X-Outside"] == ""
  end

  test "the catch runs in the phase the error happened in (a body step)" do
    append = %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

    # A Fail after a body step fails in the body phase (it runs where the
    # walk reaches it, after the body steps before it).
    p =
      pipeline(%{
        on_receive: [
          try_node([append, fail("bad_body")], [catch_node([respond(400)], "continue")])
        ]
      })

    head = Runner.run_request(p, @request)
    assert head.status == :cont

    exchange = Runner.exchange(@request)
    {result, _log} = with_log(fn -> Runner.run_body([p], :request_body, "x", nil, exchange) end)
    assert result.status == :respond
    assert result.answer.status == 400
  end

  test "a disabled try skips everything in it" do
    node = try_node([set("X-In", "1")], [catch_node([], "continue")]) |> Map.put("enabled", false)
    result = run([node])
    refute Map.has_key?(result.message.headers, "X-In")
  end

  test "try with no error just runs its steps" do
    capture_log(fn ->
      result =
        run([try_node([set("X-In", "1")], [catch_node([set("X-Caught", "1")], "continue")])])

      assert result.message.headers["X-In"] == "1"
      refute Map.has_key?(result.message.headers, "X-Caught")
    end)
  end
end
