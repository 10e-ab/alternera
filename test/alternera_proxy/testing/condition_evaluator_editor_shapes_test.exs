defmodule AlterneraProxy.Testing.ConditionEvaluatorEditorShapesTest do
  @moduledoc """
  The test editor stores conditions in its own shape (`build_condition_for_type/3`
  in `AlterneraProxyWeb.TestsLive.Editor`): host and path carry the text under
  `"pattern"` with operator `"matches"`, and header/query offer `"matches"` as
  "matches regex". These tests feed exactly those maps to the evaluator.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.ConditionEvaluator

  defp request(overrides \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        host: "api.example.com",
        path: "/api/v1/users",
        headers: %{"content-type" => "application/json; charset=utf-8"},
        query_string: "page=2&sort=name"
      },
      overrides
    )
  end

  defp matches?(condition, request),
    do: Kernel.match?({:match, _}, ConditionEvaluator.evaluate_condition(condition, request))

  describe "canonical_operator/2" do
    test "matches is a wildcard on host and path and a regex elsewhere" do
      assert ConditionEvaluator.canonical_operator("host", "matches") == "wildcard"
      assert ConditionEvaluator.canonical_operator("path", "matches") == "wildcard"
      assert ConditionEvaluator.canonical_operator("header", "matches") == "regex"
      assert ConditionEvaluator.canonical_operator("query", "matches") == "regex"
    end

    test "every other operator is returned unchanged" do
      for op <- ~w(equals equals_without_query starts_with contains regex wildcard) do
        assert ConditionEvaluator.canonical_operator("host", op) == op
        assert ConditionEvaluator.canonical_operator("header", op) == op
      end
    end
  end

  describe "host condition as the editor stores it" do
    test "a wildcard pattern matches any subdomain" do
      condition = %{"type" => "host", "operator" => "matches", "pattern" => "*.example.com"}

      assert matches?(condition, request())
      refute matches?(condition, request(%{host: "api.other.test"}))
    end

    test "a pattern without a wildcard must match the host exactly" do
      condition = %{"type" => "host", "operator" => "matches", "pattern" => "api.example.com"}

      assert matches?(condition, request())
      refute matches?(condition, request(%{host: "www.example.com"}))
    end

    test "the host is compared without its port" do
      condition = %{"type" => "host", "operator" => "matches", "pattern" => "api.example.com"}

      assert matches?(condition, request(%{host: "api.example.com:8443"}))
    end

    test "the API's value key still works, and wins over pattern" do
      assert matches?(
               %{"type" => "host", "operator" => "equals", "value" => "api.example.com"},
               request()
             )

      refute matches?(
               %{"type" => "host", "value" => "other.test", "pattern" => "api.example.com"},
               request()
             )
    end
  end

  describe "path condition as the editor stores it" do
    test "a wildcard pattern matches the path" do
      condition = %{"type" => "path", "operator" => "matches", "pattern" => "/api/v1/*"}

      assert matches?(condition, request())
      refute matches?(condition, request(%{path: "/api/v2/users"}))
    end

    test "a pattern without a wildcard must match the path exactly" do
      condition = %{"type" => "path", "operator" => "matches", "pattern" => "/api/v1/users"}

      assert matches?(condition, request())
      refute matches?(condition, request(%{path: "/api/v1/users/42"}))
    end
  end

  describe "header condition with the editor's matches regex option" do
    test "the value is a regex" do
      condition = %{
        "type" => "header",
        "field" => "Content-Type",
        "operator" => "matches",
        "value" => "^application/(json|xml)"
      }

      assert matches?(condition, request())
      refute matches?(condition, request(%{headers: %{"content-type" => "text/plain"}}))
    end
  end

  describe "query condition with the editor's matches regex option" do
    test "the value is a regex" do
      condition = %{
        "type" => "query",
        "field" => "page",
        "operator" => "matches",
        "value" => "^\\d+$"
      }

      assert matches?(condition, request())
      refute matches?(condition, request(%{query_string: "page=two"}))
    end
  end
end
