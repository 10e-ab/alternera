defmodule AlterneraProxy.Pipelines.RunnerContextTest do
  @moduledoc """
  Context at run time (spec 063 FR-021b, FR-022): a pipeline writes a name
  it declares, once; the pipelines entered after it in the cascade read it
  (C15, C17), a pipeline entered before it does not (C19), and a second
  write of a set name fails the step (C10).
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner

  @request %{headers: %{"x-id" => "r1"}, query_string: "", url: "http://h/p"}

  defp script(source, target),
    do: %{
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "target" => target}
    }

  defp pipeline(id, steps, context \\ [], after_steps \\ []) do
    Map.merge(
      %{id: id, name: id, tenant_id: nil, context: context},
      Runner.prepare(%{on_receive: steps, on_send: after_steps})
    )
  end

  defp after_read(id),
    do: [
      script(~s|return context.request_id or "none"|, %{
        "in" => "response_headers",
        "name" => "x-" <> id
      })
    ]

  # The owner: writes request_id from the x-id header.
  defp owner(steps \\ []) do
    pipeline(
      "owner",
      [script(~s|return req.headers["x-id"]|, %{"in" => "context", "name" => "request_id"})] ++
        steps,
      [%{"name" => "request_id", "type" => "text"}]
    )
  end

  # A pipeline that copies what it sees of context.request_id into a variable.
  defp reader(id),
    do:
      pipeline(id, [
        script(~s|return context.request_id or "none"|, %{
          "in" => "request_headers",
          "name" => "x-" <> id
        })
      ])

  defp cascade(pipelines) do
    Enum.reduce(pipelines, @request, fn pipeline, request ->
      {message, _applied, _continue?} = Runner.cascade_step(pipeline, request)
      message
    end)
  end

  test "the pipelines entered after the owner read its value, at every level (C15, C17)" do
    message = cascade([owner(), reader("inner"), reader("innermost")])

    assert message.headers["x-inner"] == "r1"
    assert message.headers["x-innermost"] == "r1"
  end

  test "the owner's own later steps read it (C16)" do
    message =
      cascade([
        owner([script(~s|return context.request_id|, %{"in" => "vars", "name" => "own"})])
      ])

    assert message.pipeline_vars["own"] == "r1"
  end

  test "a pipeline entered before the owner does not read it (C19)" do
    message = cascade([reader("outer"), owner()])
    assert message.headers["x-outer"] == "none"
  end

  test "context is carried on the request's state, not as a variable (C23)" do
    message = cascade([owner()])
    refute Map.has_key?(message[:pipeline_vars] || %{}, "request_id")
    assert %{"request_id" => %{value: "r1", owner: "owner"}} = message.pipeline_state.context
    assert message.pipeline_state.cascade == ["owner"]
  end

  test "a second write of a set name fails the step, the first value stays (C10)" do
    twice =
      owner([script(~s|return "r2"|, %{"in" => "context", "name" => "request_id"})])

    capture_log(fn ->
      result =
        Runner.run_request(twice, Map.put(@request, :pipeline_state, %{cascade: ["owner"]}))

      assert result.status == :error
      assert result.error.message =~ "context request_id is already set"
    end)
  end

  test "the step that wrote records what it wrote on its outcome (C13)" do
    result = Runner.run_request(owner(), @request)
    [outcome] = List.flatten(result.outcomes)
    assert outcome.context == %{"request_id" => "r1"}
  end

  describe "the response phase" do
    test "the owner's After and an inner pipeline's After read it; an outer one's does not" do
      outer = pipeline("outer", [], [], after_read("outer-after"))

      owner =
        pipeline(
          "owner",
          [script(~s|return req.headers["x-id"]|, %{"in" => "context", "name" => "request_id"})],
          [%{"name" => "request_id", "type" => "text"}],
          after_read("owner-after")
        )

      inner = pipeline("inner", [], [], after_read("inner-after"))

      message = cascade([outer, owner, inner])

      result =
        Runner.run_response(
          [outer, owner, inner],
          %{status: 200, headers: %{}},
          Runner.exchange(message)
        )

      assert result.message.headers["x-owner-after"] == "r1"
      assert result.message.headers["x-inner-after"] == "r1"
      assert result.message.headers["x-outer-after"] == "none"
    end
  end

  test "a Respond in the owner's Before: nothing inside runs, the value stays on the state (C24)" do
    respond = %{
      "plugin" => "respond",
      "settings" => %{
        "status" => 418,
        "body" => "${context.request_id}",
        "content_type" => "text/plain"
      }
    }

    {message, applied} =
      Enum.reduce_while([owner([respond]), reader("inner")], {@request, []}, fn pipeline,
                                                                                {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)

        if continue?,
          do: {:cont, {next, applied ++ [one]}},
          else: {:halt, {next, applied ++ [one]}}
      end)

    {message, _applied} = Runner.finish_cascade(message, applied)

    assert length(applied) == 1
    assert message.pipeline_result.answer.body == "r1"
    refute Map.has_key?(message[:pipeline_vars] || %{}, "inner")
    assert %{"request_id" => %{value: "r1"}} = message.pipeline_state.context
  end

  describe "a Rewrite reads it" do
    defp set_header(name, value),
      do: %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
      }

    test "on the request, after the write" do
      message = cascade([owner([set_header("x-ctx", "id=${context.request_id}")])])
      assert message.headers["x-ctx"] == "id=r1"
    end

    test "on the response: the owner's After and an inner pipeline's After" do
      owner =
        pipeline(
          "owner",
          [script(~s|return req.headers["x-id"]|, %{"in" => "context", "name" => "request_id"})],
          [%{"name" => "request_id", "type" => "text"}],
          [set_header("x-owner", "${context.request_id}")]
        )

      inner = pipeline("inner", [], [], [set_header("x-inner", "${context.request_id}")])

      message = cascade([owner, inner])

      result =
        Runner.run_response(
          [owner, inner],
          %{status: 200, headers: %{}},
          Runner.exchange(message)
        )

      assert result.message.headers["x-owner"] == "r1"
      assert result.message.headers["x-inner"] == "r1"
    end
  end

  describe "calls (C18)" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
      %{tenant: tenant}
    end

    defp call(id),
      do: %{
        "plugin" => "call",
        "settings" => %{"pipeline_id" => id, "inputs" => [], "targets" => []}
      }

    defp callee(tenant, id, steps, context \\ []) do
      %{
        id: id,
        name: id,
        tenant_id: tenant,
        context: context,
        parameters: [],
        before: [],
        implementation: steps,
        after: [],
        on_error: []
      }
    end

    defp read_into(name),
      do:
        script(~s|return context.request_id or "none"|, %{
          "in" => "request_headers",
          "name" => "x-" <> name
        })

    test "a pipeline the owner calls reads its context", %{tenant: t} do
      :ets.insert(
        :pipelines_cache,
        {{t, :pipelines}, [callee(t, "callee", [read_into("called")])]}
      )

      message = cascade([%{owner([call("callee")]) | tenant_id: t}])
      assert message.headers["x-called"] == "r1"
    end

    test "a pipeline called by a callee reads the callee's own context", %{tenant: t} do
      writer =
        callee(
          t,
          "writer",
          [
            script(~s|return "w1"|, %{"in" => "context", "name" => "request_id"}),
            call("reader")
          ],
          [%{"name" => "request_id", "type" => "text"}]
        )

      :ets.insert(
        :pipelines_cache,
        {{t, :pipelines}, [writer, callee(t, "reader", [read_into("nested")])]}
      )

      message = cascade([%{pipeline("caller", [call("writer")]) | tenant_id: t}])
      assert message.headers["x-nested"] == "w1"
    end
  end

  test "a name the pipeline does not declare is not written" do
    undeclared =
      pipeline("p", [script(~s|return "x"|, %{"in" => "context", "name" => "request_id"})])

    capture_log(fn ->
      result = Runner.run_request(undeclared, @request)
      assert result.status == :error
      assert result.error.message =~ "context request_id is not declared by this pipeline"
    end)
  end
end
