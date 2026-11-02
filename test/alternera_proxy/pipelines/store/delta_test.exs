defmodule AlterneraProxy.Pipelines.Store.DeltaTest do
  @moduledoc """
  A cache container's phase delta (spec 062 R5, data-model PhaseDelta):
  what its steps changed, as edits, never as a copy of the message.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Store.Delta
  alias AlterneraProxy.Plugin.Location

  @scope {"p", "p"}

  defp frame(phase, overrides \\ %{}) do
    base = %{
      phase: phase,
      msg: nil,
      body: nil,
      content_type: nil,
      directives: %{},
      last_value: nil,
      ex: %{vars: %{}, request: nil, response: nil, steps: %{}, building: nil, secrets: []}
    }

    Map.merge(base, overrides)
  end

  defp request(headers, vars \\ %{}),
    do: %{method: "GET", path: "/a", headers: headers, pipeline_vars: vars}

  defp round_trip(before, after_frame, target) do
    delta = Delta.diff(Delta.snapshot(before, @scope), Delta.snapshot(after_frame, @scope))
    Delta.apply(target, delta, @scope)
  end

  test "header edits by name; the target's other headers stay" do
    before = frame(:request, %{msg: request(%{"Authorization" => "a", "X-Old" => "1"})})

    after_frame =
      frame(:request, %{msg: request(%{"Authorization" => "a", "X-New" => "n"})})

    delta = Delta.diff(Delta.snapshot(before, @scope), Delta.snapshot(after_frame, @scope))
    assert delta.heads.msg.headers == [{:delete, "X-Old", nil}, {:set, "X-New", "n"}]

    target = frame(:request, %{msg: request(%{"Authorization" => "b", "x-old" => "2"})})
    replayed = Delta.apply(target, delta, @scope)
    assert replayed.msg.headers == %{"Authorization" => "b", "X-New" => "n"}
  end

  test "a step's dry run that would write the response carries over" do
    building = %{
      pipeline_id: "p",
      status: nil,
      headers: %{},
      body: nil,
      step_id: nil,
      written?: false,
      would_write?: false
    }

    with_building = fn building ->
      frame(:request, %{
        msg: request(%{}),
        ex: %{
          vars: %{},
          request: nil,
          response: nil,
          steps: %{},
          building: building,
          secrets: []
        }
      })
    end

    before = with_building.(building)
    after_frame = with_building.(%{building | would_write?: true})

    assert round_trip(before, after_frame, before).ex.building.would_write?
  end

  test "a set keeps the target's spelling of an existing header" do
    before = frame(:request, %{msg: request(%{"x-rate" => "0"})})
    after_frame = frame(:request, %{msg: request(%{"x-rate" => "1"})})
    target = frame(:request, %{msg: request(%{"X-Rate" => "9"})})

    assert round_trip(before, after_frame, target).msg.headers == %{"X-Rate" => "1"}
  end

  test "list headers (a response head) replay as edits too" do
    response = fn headers -> %{status: 200, headers: headers} end
    before = frame(:response, %{msg: response.([{"a", "1"}, {"set-cookie", "x"}])})
    after_frame = frame(:response, %{msg: response.([{"a", "1"}, {"X-Cache", "hit"}])})
    target = frame(:response, %{msg: response.([{"a", "2"}, {"Set-Cookie", "y"}])})

    assert round_trip(before, after_frame, target).msg.headers == [{"a", "2"}, {"X-Cache", "hit"}]
  end

  test "variables on the request: set and delete" do
    before = frame(:request, %{msg: request(%{}, %{"keep" => 1, "gone" => 2})})
    after_frame = frame(:request, %{msg: request(%{}, %{"keep" => 1, "new" => 3})})
    target = frame(:request, %{msg: request(%{}, %{"keep" => 5, "gone" => 6})})

    assert round_trip(before, after_frame, target).msg.pipeline_vars == %{"keep" => 5, "new" => 3}
  end

  test "the outer variable is diffed per key" do
    outer = Location.outer_key()
    before = frame(:response, %{ex: %{frame(:response).ex | vars: %{outer => %{"a" => 1}}}})

    after_frame =
      frame(:response, %{ex: %{frame(:response).ex | vars: %{outer => %{"a" => 1, "b" => 2}}}})

    target = frame(:response, %{ex: %{frame(:response).ex | vars: %{outer => %{"a" => 7}}}})

    assert round_trip(before, after_frame, target).ex.vars == %{outer => %{"a" => 7, "b" => 2}}
  end

  test "head fields, step outputs, body and last value" do
    before =
      frame(:request_body, %{
        body: {:inline, "x"},
        content_type: "text/plain",
        ex: %{frame(:request_body).ex | request: request(%{})}
      })

    after_frame =
      frame(:request_body, %{
        body: {:inline, "x!"},
        content_type: "text/plain",
        last_value: "v",
        ex: %{
          frame(:request_body).ex
          | request: %{request(%{}) | path: "/b"},
            steps: %{@scope => %{"t" => %{"body" => "x!"}}}
        }
      })

    target =
      frame(:request_body, %{
        body: {:inline, "other"},
        ex: %{frame(:request_body).ex | request: request(%{"H" => "1"})}
      })

    replayed = round_trip(before, after_frame, target)
    assert replayed.body == {:inline, "x!"}
    assert replayed.last_value == "v"
    assert replayed.ex.request.path == "/b"
    assert replayed.ex.request.headers == %{"H" => "1"}
    assert replayed.ex.steps == %{@scope => %{"t" => %{"body" => "x!"}}}
  end

  test "nothing changed is an empty delta" do
    f = frame(:request, %{msg: request(%{"A" => "1"})})
    assert Delta.empty?(Delta.diff(Delta.snapshot(f, @scope), Delta.snapshot(f, @scope)))
  end

  test "secrets the steps stamped are noticed" do
    before = frame(:request)
    after_frame = frame(:request, %{ex: %{frame(:request).ex | secrets: [:request_headers]}})

    assert Delta.diff(Delta.snapshot(before, @scope), Delta.snapshot(after_frame, @scope)).secrets?
  end
end
