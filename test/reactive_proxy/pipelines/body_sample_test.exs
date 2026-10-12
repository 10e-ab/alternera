defmodule ReactiveProxy.Pipelines.BodySampleTest do
  @moduledoc """
  `BodySample.sample/3`: a JSON body over the threshold with every array,
  at every depth, cut to its first items; objects keep their keys in their
  order; a body that is not JSON, small, or has nothing to cut stays as it
  is. And `Preview.run/3`'s `:sample` option, which runs the response body
  steps on it and leaves the request, and the cap's judgement, alone.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.PipelineFactory
  alias ReactiveProxy.Pipelines.BodySample
  alias ReactiveProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defp items(n), do: for(i <- 1..n, do: %{"id" => i, "tags" => Enum.to_list(1..20)})

  test "cuts every array at every depth and keeps the object's key order" do
    body = ~s({"zz":1,"items":) <> Jason.encode!(items(2000)) <> ~s(,"total":50})
    assert byte_size(body) > 65_536

    assert {:sampled, sample} = BodySample.sample(body, 3)
    assert String.starts_with?(sample, ~s({"zz":1,"items":[))
    decoded = Jason.decode!(sample)
    assert length(decoded["items"]) == 3
    assert Enum.all?(decoded["items"], &(length(&1["tags"]) == 3))
    assert decoded["total"] == 50
  end

  test "a body of 64 KB or less is never sampled" do
    body = Jason.encode!(items(50))
    assert byte_size(body) < 65_536
    assert BodySample.sample(body, 3) == :as_is
  end

  test "a body under the threshold, not JSON, or with nothing to cut is as it is" do
    assert BodySample.sample(Jason.encode!(items(50)), 3) == :as_is
    assert BodySample.sample(String.duplicate("x", 100_000), 3) == :as_is
    assert BodySample.sample(~s({"a":") <> String.duplicate("x", 100_000) <> ~s("}), 3) == :as_is
  end

  defp exchange(response_body, attrs \\ %{}) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: @tenant,
        direction: :forward,
        method: "POST",
        url: "https://api.example.com/c",
        request_headers: %{"content-type" => "application/json"},
        request_text_body: response_body,
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: response_body
      },
      attrs
    )
  end

  defp pipeline(steps) do
    Map.merge(
      %{id: nil, name: "p", tenant_id: @tenant, host_pattern: "api.example.com", conditions: []},
      PipelineFactory.sections_from(steps)
    )
  end

  defp script(direction),
    do: %{
      "plugin" => "script",
      "settings" => %{
        "direction" => direction,
        "language" => "lua",
        "source" =>
          "local i = json.decode(#{if direction == "request", do: "req", else: "res"}.body)\nreturn json.encode(obj(\"n\", #i.items))"
      }
    }

  @sample %{max_items: 5}

  # Over the 64 KB floor, so the sample applies.
  defp items_body, do: ~s({"items":) <> Jason.encode!(items(1500)) <> "}"

  test "the response body steps run on the sample, marked, and the request on the whole body" do
    body = items_body()

    result =
      Preview.run(pipeline([script("request"), script("response")]), exchange(body),
        body_transformations_enabled: true,
        body_cap: 10_000_000,
        sample: @sample
      )

    assert result.bodies.response.after == ~s({"n":5})
    assert %{max_items: 5, size: size} = result.bodies.response.sampled
    assert size == byte_size(body)

    assert result.bodies.request.after == ~s({"n":1500})
    refute Map.has_key?(result.bodies.request, :sampled)
  end

  test "a body over the cap is judged on its whole size, not the sample's" do
    body = items_body()

    result =
      Preview.run(pipeline([script("response")]), exchange(body),
        body_transformations_enabled: true,
        body_cap: 70_000,
        sample: @sample
      )

    refute is_map(result.bodies.response) and Map.has_key?(result.bodies.response, :sampled)
    refute match?(%{after: _}, result.bodies.response)
  end

  test "without the option nothing is sampled" do
    body = items_body()

    result =
      Preview.run(pipeline([script("response")]), exchange(body),
        body_transformations_enabled: true,
        body_cap: 10_000_000
      )

    assert result.bodies.response.after == ~s({"n":1500})
  end
end
