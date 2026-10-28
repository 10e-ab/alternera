defmodule AlterneraProxy.Pipelines.PreviewOnErrorTest do
  @moduledoc """
  The preview hands an error the request head phase left uncaught to On
  error as the cascade's end does: this pipeline's own first, then the
  outer pipelines' (`:outer`) that wrap it, inner to outer, each starting
  from the variables the last one left. An answer is the request side's,
  this pipeline's After does not run on it, and on the way out only the
  pipelines outside the one that answered run their response side. What
  each outer pipeline's On error did is listed in `outer_on_error`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  @fail %{
    "id" => "bad",
    "plugin" => "fail",
    "settings" => %{"type" => "teapot", "message" => "no", "status" => 418}
  }

  @continue %{"id" => "continue", "plugin" => "continue"}

  defp header(name),
    do: %{
      "id" => "set-#{String.downcase(name)}",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => "1"}}]}
    }

  defp exchange do
    %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: @tenant,
      method: "GET",
      url: "https://api.example.com/orders",
      request_headers: %{},
      status_code: 200,
      response_headers: %{"content-type" => "text/plain"},
      response_text_body: "ok"
    }
  end

  defp pipeline(sections) do
    %{
      id: "p",
      name: "orders",
      tenant_id: @tenant,
      host_pattern: "api.example.com",
      conditions: []
    }
    |> Map.merge(PipelineFactory.sections_from([]))
    |> Map.merge(sections)
  end

  # A pipeline placed before this one on the exchange, wrapping it.
  defp outer(id, sections) do
    Map.merge(
      %{
        id: id,
        name: "outer #{id}",
        enabled: true,
        host_pattern: "api.example.com",
        conditions: [],
        parameters: [],
        before: [],
        implementation: [@continue],
        after: [],
        on_error: []
      },
      sections
    )
  end

  # Declares `own`, which the pipeline inside it fills, and answers with it.
  defp answering do
    outer("answering", %{
      parameters: [%{"name" => "own", "kind" => "inner", "type" => "text"}],
      on_error: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{
            "status" => 404,
            "body" => "${input.own}",
            "content_type" => "text/plain"
          }
        }
      ]
    })
  end

  defp filling do
    outer("filling", %{
      on_error: [
        %{
          "id" => "fill",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => "return 'from the inner one'",
            "target" => %{"in" => "outer", "name" => "own"}
          }
        }
      ]
    })
  end

  defp run(pipeline, opts) do
    Preview.run(
      pipeline,
      exchange(),
      Keyword.merge([body_transformations_enabled: true, body_cap: 1_000], opts)
    )
  end

  test "the outer pipelines' On error answer, inner to outer, the inner one's value reaching the outer" do
    result =
      run(pipeline(%{on_receive: [@fail], on_send: [header("X-Own")]}),
        outer: [answering(), filling()]
      )

    assert %{status: :respond, handled_by: "answering", answer: %{status: 404}} =
             result.request_stop

    assert [
             %{pipeline_id: "filling", outcomes: [_fill]},
             %{pipeline_id: "answering", outcomes: [%{outcome: :responded}]}
           ] = result.outer_on_error

    assert result.response.before.status == 404
    # The answer comes from outside this pipeline: its After does not run on it.
    refute Map.has_key?(result.response.after.headers, "X-Own")
    assert %{answer?: true, after: "from the inner one"} = result.bodies.response
  end

  # This pipeline's own On error: fills the inner parameter `own` of the
  # pipeline around it, and does not answer.
  @fill_own %{
    "id" => "fill-own",
    "plugin" => "script",
    "settings" => %{
      "language" => "lua",
      "source" => "return 'from this one'",
      "target" => %{"in" => "outer", "name" => "own"}
    }
  }

  test "the Values hold what this pipeline's own On error wrote on the request side" do
    result = run(pipeline(%{on_receive: [@fail], on_error: [@fill_own]}), outer: [answering()])

    assert %{handled_by: "answering"} = result.request_stop
    assert result.variables.outer == %{"own" => "from this one"}
    assert "own" in result.variables.written.outer
  end

  test "the Values hold what this pipeline's own On error wrote on the response side" do
    result =
      run(pipeline(%{on_receive: [], on_send: [@fail], on_error: [@fill_own]}),
        outer: [answering()]
      )

    assert result.variables.outer == %{"own" => "from this one"}
    assert "own" in result.variables.written.outer
  end

  test "on the way out only the pipelines outside the one that answered run their After" do
    outermost = outer("outermost", %{after: [header("X-Outermost")]})
    answering = %{answering() | after: [header("X-Answering")]}

    result = run(pipeline(%{on_receive: [@fail]}), outer: [outermost, answering, filling()])

    assert result.request_stop.handled_by == "answering"
    # The one that answered and those inside it are not on the way out.
    assert %{pipelines: [%{id: "outermost"}], response: %{after: %{headers: headers}}} =
             result.way_out

    assert Map.has_key?(headers, "X-Outermost")
    refute Map.has_key?(headers, "X-Answering")
  end

  test "when the outermost pipeline's On error answered there is no way out" do
    result = run(pipeline(%{on_receive: [@fail]}), outer: [answering(), filling()])

    assert result.request_stop.handled_by == "answering"
    assert result.way_out == nil
  end

  test "this pipeline's own On error comes first and its outcomes join the request's" do
    own = %{
      "id" => "own-answer",
      "plugin" => "respond",
      "settings" => %{"status" => 503, "body" => "own"}
    }

    result = run(pipeline(%{on_receive: [@fail], on_error: [own]}), outer: [answering()])

    assert %{status: :respond, answer: %{status: 503}, handled_by: "p"} = result.request_stop
    assert Enum.any?(result.request_outcomes, &(&1.id == "own-answer"))
    assert result.outer_on_error == []
    assert result.response.before.status == 503
  end

  test "a disabled outer pipeline, or one that wraps nothing, is passed over" do
    disabled = %{answering() | enabled: false}
    upstream = %{answering() | id: "upstream", implementation: [%{"plugin" => "upstream"}]}

    result = run(pipeline(%{on_receive: [@fail]}), outer: [disabled, upstream])

    # The Fail step's status reaches the client (spec 065, D1).
    assert result.request_stop.status == :error
    assert result.outer_on_error == []
    assert result.response.before.status == 418
  end

  test "with no outer pipelines an error nothing answered still fails closed" do
    result = run(pipeline(%{on_receive: [@fail]}), [])

    # The Fail step's status reaches the client (spec 065, D1).
    assert result.request_stop.status == :error
    assert result.outer_on_error == []
    assert result.response.before.status == 418
  end

  test "mask/2 keeps what the outer pipelines' On error did" do
    result =
      pipeline(%{on_receive: [@fail]})
      |> run(outer: [answering(), filling()])
      |> Preview.mask(:unmasked)

    assert [%{pipeline_id: "filling"}, %{pipeline_id: "answering"}] = result.outer_on_error
  end
end
