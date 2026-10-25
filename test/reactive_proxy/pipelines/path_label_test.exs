defmodule ReactiveProxy.Pipelines.PathLabelTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.PathLabel

  defp path(operator, pattern, extra \\ %{}),
    do: Map.merge(%{"type" => "path", "operator" => operator, "pattern" => pattern}, extra)

  test "an equals, template or starts_with path condition offers its pattern as written" do
    assert PathLabel.suggest([path("equals", "/v1/ping")]) == "/v1/ping"

    assert PathLabel.suggest([path("template", "/erp-sapi/v1/items/{id}")]) ==
             "/erp-sapi/v1/items/{id}"

    assert PathLabel.suggest([path("starts_with", "/erp-sapi/v1")]) == "/erp-sapi/v1"
  end

  test "a path condition without an operator is equality; one kept under value counts" do
    assert PathLabel.suggest([%{"type" => "path", "value" => "/health"}]) == "/health"
  end

  test "other operators, negated, disabled and blank conditions offer nothing" do
    for condition <- [
          path("regex", "^/v1/.*"),
          path("wildcard", "*/health"),
          path("contains", "orders"),
          path("equals_with_query", "/a?b=1"),
          path("equals", "/a", %{"negate" => true}),
          path("equals", "/a", %{"enabled" => false}),
          path("equals", "  "),
          %{"type" => "method", "value" => "GET"}
        ] do
      assert PathLabel.suggest([condition]) == nil, inspect(condition)
    end

    assert PathLabel.suggest([]) == nil
    assert PathLabel.suggest(nil) == nil
  end

  test "an exact path wins over a prefix; otherwise the first counts" do
    assert PathLabel.suggest([path("starts_with", "/api"), path("equals", "/api/ping")]) ==
             "/api/ping"

    assert PathLabel.suggest([path("template", "/a/{id}"), path("equals", "/b")]) == "/a/{id}"
    assert PathLabel.suggest([path("starts_with", "/a"), path("starts_with", "/b")]) == "/a"
  end

  test "nothing is suggested when the labels already have a path" do
    conditions = [path("equals", "/v1/ping")]

    assert PathLabel.suggest(conditions, %{"app" => "x"}) == "/v1/ping"
    assert PathLabel.suggest(conditions, nil) == "/v1/ping"
    assert PathLabel.suggest(conditions, %{"path" => "ping"}) == nil
  end
end
