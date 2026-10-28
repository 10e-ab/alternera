defmodule AlterneraProxy.Pipelines.BodySampleTest do
  @moduledoc """
  `BodySample.sample/2`: a JSON body over the threshold with every array,
  at every depth, cut to its first items; objects keep their keys in their
  order; what is still over the size cap cut to fit, as valid JSON; a
  body that is small, not JSON, or has nothing to cut stays as it is. And `Preview.run/3`'s `:sample` option, which runs the response body
  steps on it and leaves the request, and the cap's judgement, alone.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.BodySample
  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  @big %{max_items: 3, max_bytes: 10_000_000}

  defp opts(max_items), do: %{@big | max_items: max_items}

  defp items(n), do: for(i <- 1..n, do: %{"id" => i, "tags" => Enum.to_list(1..20)})

  test "cuts every array at every depth and keeps the object's key order" do
    body = ~s({"zz":1,"items":) <> Jason.encode!(items(2000)) <> ~s(,"total":50})
    assert byte_size(body) > 65_536

    assert {:sampled, sample, %{items?: true, capped?: false}} = BodySample.sample(body, opts(3))
    assert String.starts_with?(sample, ~s({"zz":1,"items":[))
    decoded = Jason.decode!(sample)
    assert length(decoded["items"]) == 3
    assert Enum.all?(decoded["items"], &(length(&1["tags"]) == 3))
    assert decoded["total"] == 50
  end

  test "a body of 64 KB or less is never sampled" do
    body = Jason.encode!(items(50))
    assert byte_size(body) < 65_536
    assert BodySample.sample(body, opts(3)) == :as_is
  end

  test "a body under the threshold, not JSON, or with nothing to cut is as it is" do
    assert BodySample.sample(Jason.encode!(items(50)), opts(3)) == :as_is
    assert BodySample.sample(String.duplicate("x", 100_000), opts(3)) == :as_is

    assert BodySample.sample(~s({"a":") <> String.duplicate("x", 100_000) <> ~s("}), opts(3)) ==
             :as_is
  end

  defp big_item(i),
    do: ~s({"id":#{i},"blob":) <> Jason.encode!(String.duplicate("é\"x", 20_000)) <> "}"

  test "a sample still over the cap is cut to fit and stays valid JSON, in order" do
    body = ~s({"head":1,"items":[) <> Enum.map_join(1..40, ",", &big_item/1) <> ~s(],"tail":2})

    assert {:sampled, sample, %{items?: true, capped?: true}} =
             BodySample.sample(body, %{max_items: 10, max_bytes: 200_000})

    assert byte_size(sample) <= 200_000
    assert byte_size(sample) > 190_000
    assert String.starts_with?(sample, ~s({"head":1,"items":[{"id":1,))
    decoded = Jason.decode!(sample, objects: :ordered_objects)
    kept = decoded["items"]
    assert length(kept) in 1..10
    assert Enum.map(kept, & &1["id"]) == Enum.to_list(1..length(kept))
    refute Map.has_key?(Map.new(decoded.values), "tail")
  end

  test "a body with nothing to cut but over the cap is cut by size alone" do
    body = Jason.encode!(%{"a" => String.duplicate("x", 300_000), "b" => 1})

    assert {:sampled, sample, %{items?: false, capped?: true}} =
             BodySample.sample(body, %{max_items: 10, max_bytes: 100_000})

    assert byte_size(sample) == 100_000
    assert %{"a" => a} = Jason.decode!(sample)
    assert String.starts_with?(String.duplicate("x", 300_000), a)
  end

  test "a body that is not a JSON object or array is never cut" do
    assert BodySample.sample(String.duplicate("aé", 100_000), %{max_items: 10, max_bytes: 70_000}) ==
             :as_is

    xml = "<a>" <> String.duplicate("<b>x</b>", 20_000) <> "</a>"
    assert BodySample.sample(xml, %{max_items: 10, max_bytes: 70_000}) == :as_is
  end

  test "describe/1 says what the sample kept" do
    assert BodySample.describe(%{items?: true, capped?: false, max_items: 10, max_bytes: 524_288}) ==
             "the first 10 items of each array"

    assert BodySample.describe(%{items?: true, capped?: true, max_items: 10, max_bytes: 524_288}) ==
             "the first 10 items of each array, cut to its first 512 KB"

    assert BodySample.describe(%{items?: false, capped?: true, max_items: 10, max_bytes: 524_288}) ==
             "its first 512 KB"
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

  @sample %{max_items: 5, max_bytes: 10_000_000}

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

    # Over the cap traffic does not hold the body, so the step is refused
    # (Over the limit is Refuse by default), not run on the sample.
    assert %{stop: %{error: %{type: "body_too_large"}}} = result.bodies.response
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
