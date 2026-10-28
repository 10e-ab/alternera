defmodule AlterneraProxy.Matching.HeadsTest do
  @moduledoc """
  `AlterneraProxy.Matching.heads/3` (contracts/matching.md §3): which facts a
  compiler may bake into a clause head, and which conditions the head then
  proves in full.

  Before 044 each compiler derived its own head. `Pipelines.Compiler` trimmed
  the leading `/` off paths, downcased exact hosts, read `headers`/`header`
  and the legacy `comparison` key and refused negated conditions;
  `TestsCompiler` kept paths raw, kept host values as written, read only
  `header` with `operator`, refused `{{VAR}}` values and alone promoted `url`
  conditions. One head function now answers for both, and each compiler
  says which slots it renders.

  Pure: no database, no processes.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Testing.ConditionEvaluator

  # Pipelines render no url slot; tests do.
  @pipeline_slots [:method, :path, :host, :port, :header, :query]
  @tests_slots @pipeline_slots ++ [:url]

  defp pipeline_head(conditions, host_pattern),
    do: Matching.heads(conditions, host_pattern, slots: @pipeline_slots)

  defp tests_head(conditions), do: Matching.heads(conditions, nil, slots: @tests_slots)

  describe "fixed condition set, pipelines slots" do
    # §3: the pipelines compiler's head for a fully bakeable pipeline.
    test "bakes method, path, host, port, header and query; leaves the rest residual" do
      conditions = [
        %{"type" => "method", "value" => "get"},
        %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
        %{"type" => "headers", "pattern" => "X-Token", "value" => "secret"},
        %{"type" => "header", "field" => "Accept", "operator" => "equals", "value" => "json"},
        %{"type" => "query", "name" => "a", "operator" => "equals", "value" => "1"},
        %{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}
      ]

      head = pipeline_head(conditions, "Example.com:8443")

      assert head.method == {:exact, "GET"}
      assert head.path == {:equals, "api/users"}
      assert head.host == {:exact, "example.com"}
      assert head.port == {:exact, 8443}
      assert head.header == [{"accept", "json"}, {"x-token", "secret"}]
      assert head.query == [{"a", "1"}]
      assert head.url == nil
      assert head.host_proven? == true
      assert head.covered == MapSet.new([0, 1, 2, 3, 4])
    end
  end

  describe "fixed condition set, tests slots" do
    # §3: the tests compiler's head; host from a host condition, downcased.
    test "bakes method, path prefix, host, header and query" do
      conditions = [
        %{"type" => "method", "value" => "POST"},
        %{"type" => "host", "operator" => "equals", "value" => "API.Example.com"},
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/api"},
        %{"type" => "header", "field" => "X-Token", "operator" => "equals", "value" => "secret"},
        %{"type" => "query", "field" => "a", "operator" => "equals", "value" => "1"},
        %{"type" => "request_body", "operator" => "contains", "value" => "x"}
      ]

      head = tests_head(conditions)

      assert head.method == {:exact, "POST"}
      assert head.host == {:exact, "api.example.com"}
      assert head.path == {:starts_with, "api"}
      assert head.port == :any
      assert head.header == [{"x-token", "secret"}]
      assert head.query == [{"a", "1"}]
      assert head.url == nil
      assert head.covered == MapSet.new([0, 1, 2, 3, 4])
    end

    # §3 "host": operator canonicalises to equals; "matches" is a wildcard,
    # so it is not baked.
    test "a host condition with matches is not baked" do
      head =
        tests_head([%{"type" => "host", "operator" => "matches", "value" => "*.example.com"}])

      assert head.host == :any
      assert head.covered == MapSet.new()
    end

    # §3 "host": an empty value is not baked.
    test "an empty host value is not baked" do
      head = tests_head([%{"type" => "host", "operator" => "equals", "value" => ""}])
      assert head.host == :any
      assert head.covered == MapSet.new()
    end
  end

  describe "never baked" do
    # §3: negate, disabled and {{ never baked, whichever slot they would fill.
    test "negated, disabled and variable-bearing conditions stay residual" do
      conditions = [
        %{"type" => "method", "value" => "GET", "negate" => true},
        %{"type" => "path", "operator" => "equals", "pattern" => "/x", "negate" => "true"},
        %{"type" => "header", "field" => "x-a", "operator" => "equals", "value" => "{{TOKEN}}"},
        %{"type" => "host", "operator" => "equals", "value" => "{{HOST}}"},
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/{{BASE}}"},
        %{"type" => "query", "field" => "q", "value" => "1", "enabled" => false}
      ]

      for head <- [tests_head(conditions), pipeline_head(conditions, "example.com")] do
        assert head.method == :any
        assert head.path == :any
        assert head.header == []
        assert head.query == []
        assert head.covered == MapSet.new()
      end

      assert tests_head(conditions).host == :any
    end

    # §3: a url condition with {{ is not promoted.
    test "a variable url is not promoted" do
      head =
        tests_head([%{"type" => "url", "operator" => "equals", "pattern" => "https://{{H}}/api"}])

      assert head.url == nil
      assert head.covered == MapSet.new()
    end

    # §3 "method": the first BAKEABLE method condition; a negated one before
    # it does not block it.
    test "a negated method does not block a later plain one" do
      head =
        pipeline_head(
          [
            %{"type" => "method", "value" => "GET", "negate" => true},
            %{"type" => "method", "value" => "POST"}
          ],
          "example.com"
        )

      assert head.method == {:exact, "POST"}
      assert head.covered == MapSet.new([1])
    end
  end

  describe "method" do
    # §3 "method": lists stay residual.
    test "a method list is residual" do
      head = pipeline_head([%{"type" => "method", "value" => ["GET", "POST"]}], "example.com")
      assert head.method == :any
      assert head.covered == MapSet.new()
    end

    # §3 "method": operator equals (the default) only.
    test "a non-equals method operator is residual" do
      head =
        pipeline_head(
          [%{"type" => "method", "operator" => "regex", "value" => "GET"}],
          "example.com"
        )

      assert head.method == :any
    end
  end

  describe "path" do
    # §3 "path": equals / starts_with only, pattern leading-slash-trimmed;
    # "value" is read when "pattern" is absent.
    test "equals and starts_with are trimmed on both sides" do
      for {conditions, expected} <- [
            {[%{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}],
             {:equals, "api/users"}},
            {[%{"type" => "path", "operator" => "equals", "pattern" => "api/users"}],
             {:equals, "api/users"}},
            {[%{"type" => "path", "operator" => "starts_with", "value" => "/api"}],
             {:starts_with, "api"}}
          ] do
        assert tests_head(conditions).path == expected
        assert pipeline_head(conditions, "example.com").path == expected
        assert tests_head(conditions).covered == MapSet.new([0])
      end
    end

    test "equals drops the pattern's query; equals_with_query bakes the path only" do
      equals = [%{"type" => "path", "operator" => "equals", "pattern" => "/a/b?x=1"}]
      assert tests_head(equals).path == {:equals, "a/b"}
      assert tests_head(equals).covered == MapSet.new([0])

      with_query = [
        %{"type" => "path", "operator" => "equals_with_query", "pattern" => "/a/b?x=1"}
      ]

      assert tests_head(with_query).path == {:equals, "a/b"}
      assert pipeline_head(with_query, "example.com").path == {:equals, "a/b"}
      assert tests_head(with_query).covered == MapSet.new()
    end

    # §3 "path": other operators stay residual.
    test "contains, regex and matches are residual" do
      for operator <- ["contains", "regex", "matches"] do
        head = tests_head([%{"type" => "path", "operator" => operator, "pattern" => "/api"}])
        assert head.path == :any
        assert head.covered == MapSet.new()
      end
    end
  end

  describe "header and query" do
    # §3 "header / query": equals (also legacy comparison), name non-empty and
    # without *, value non-empty; header names downcased; first per name;
    # sorted.
    test "header names downcased, first per name baked, duplicates residual, sorted" do
      conditions = [
        %{"type" => "header", "field" => "X-B", "value" => "2"},
        %{"type" => "header", "field" => "x-a", "operator" => "equals", "value" => "1"},
        %{"type" => "header", "field" => "x-b", "operator" => "equals", "value" => "3"},
        %{"type" => "header", "field" => "x-*", "operator" => "equals", "value" => "1"},
        %{"type" => "header", "field" => "x-c", "operator" => "equals", "value" => ""},
        %{"type" => "header", "field" => "x-d", "operator" => "contains", "value" => "z"},
        %{"type" => "headers", "pattern" => "X-E", "comparison" => "equals", "value" => "5"},
        %{"type" => "header", "field" => "", "operator" => "equals", "value" => "6"}
      ]

      for head <- [tests_head(conditions), pipeline_head(conditions, "example.com")] do
        assert head.header == [{"x-a", "1"}, {"x-b", "2"}, {"x-e", "5"}]
        assert head.covered == MapSet.new([0, 1, 6])
      end
    end

    test "query names keep their case; sorted by byte order" do
      conditions = [
        %{"type" => "query", "field" => "B", "operator" => "equals", "value" => "1"},
        %{"type" => "query", "name" => "a", "operator" => "equals", "value" => "2"},
        %{"type" => "query", "pattern" => "a", "operator" => "equals", "value" => "3"},
        %{"type" => "query", "name" => "c", "operator" => "exists"}
      ]

      for head <- [tests_head(conditions), pipeline_head(conditions, "example.com")] do
        assert head.query == [{"B", "1"}, {"a", "2"}]
        assert head.covered == MapSet.new([0, 1])
      end
    end
  end

  describe "url" do
    # §3 "url": only with :url in slots; equals / equals_without_query /
    # starts_with are covered against the normalised URL and add host/path
    # prefilters.
    test "equals is promoted and yields host and path prefilters" do
      pattern = "https://example.com/api/users?a=1"
      head = tests_head([%{"type" => "url", "operator" => "equals", "pattern" => pattern}])

      assert head.url == {:nurl_equals, ConditionEvaluator.normalize_url(pattern)}
      assert head.host == {:prefilter, "example.com"}
      assert {:prefilter_equals, path} = head.path
      assert String.trim_leading(path, "/") == "api/users"
      assert head.covered == MapSet.new([0])
    end

    test "equals_without_query compares the query-stripped URL" do
      pattern = "https://example.com/api/users?zzz=1"

      head =
        tests_head([
          %{"type" => "url", "operator" => "equals_without_query", "pattern" => pattern}
        ])

      expected =
        pattern
        |> ConditionEvaluator.normalize_url()
        |> ConditionEvaluator.strip_query_params()

      assert head.url == {:nurl_nq_equals, expected}
      assert head.covered == MapSet.new([0])
    end

    test "starts_with with a path prefilters the path prefix" do
      pattern = "https://example.com/api"
      head = tests_head([%{"type" => "url", "operator" => "starts_with", "pattern" => pattern}])

      assert head.url == {:nurl_starts_with, ConditionEvaluator.normalize_url(pattern)}
      assert head.host == {:prefilter, "example.com"}
      assert {:prefilter_starts_with, path} = head.path
      assert String.trim_leading(path, "/") == "api"
    end

    # §3, as url_prefilters/2 does today: a starts_with pattern without a
    # path cannot pin the host (a longer hostname could prefix-match).
    test "starts_with without a path pins no host" do
      head =
        tests_head([
          %{"type" => "url", "operator" => "starts_with", "pattern" => "https://example.com"}
        ])

      assert {:nurl_starts_with, _} = head.url
      assert head.host == :any
      assert head.path == :any
    end

    # §3: prefilters only when no proven host/path exists.
    test "a proven host condition wins over the url prefilter" do
      head =
        tests_head([
          %{"type" => "url", "operator" => "equals", "pattern" => "https://example.com/x"},
          %{"type" => "host", "operator" => "equals", "value" => "example.com"}
        ])

      assert head.host == {:exact, "example.com"}
      assert head.covered == MapSet.new([0, 1])
    end

    # §3: other url operators are residual.
    test "regex and contains are not promoted" do
      for operator <- ["regex", "contains"] do
        head = tests_head([%{"type" => "url", "operator" => operator, "pattern" => "example"}])
        assert head.url == nil
        assert head.covered == MapSet.new()
      end
    end

    # §3: "A slot not listed in slots is never covered" — pipelines keep url
    # conditions residual and get no prefilters from them.
    test "without :url in slots a url condition is residual" do
      head =
        pipeline_head(
          [%{"type" => "url", "operator" => "equals", "pattern" => "https://example.com/x"}],
          "*"
        )

      assert head.url == nil
      assert head.path == :any
      assert head.covered == MapSet.new()
    end
  end

  describe "host_pattern" do
    # §3 "host_pattern": exact tier ⇒ {:exact, dhost}, host_proven? true.
    test "an exact pattern is downcased and proven" do
      head = pipeline_head([], "API.Example.com")
      assert head.host == {:exact, "api.example.com"}
      assert head.port == :any
      assert head.host_proven? == true
    end

    # §3: a :port suffix bakes the port.
    test "a port suffix bakes the port" do
      head = pipeline_head([], "example.com:8443")
      assert head.host == {:exact, "example.com"}
      assert head.port == {:exact, 8443}
      assert head.host_proven? == true
    end

    # §3: suffix tier ⇒ host :any, not proven (the clause body calls the shim).
    test "a wildcard suffix is not proven" do
      head = pipeline_head([], "*.example.com")
      assert head.host == :any
      assert head.host_proven? == false
    end

    # §3: pattern tier ⇒ same as suffix.
    test "a regex pattern is not proven" do
      head = pipeline_head([], "^api\\..*")
      assert head.host == :any
      assert head.host_proven? == false
    end
  end
end
