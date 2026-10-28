defmodule AlterneraProxy.Matching.TemplateOperatorTest do
  @moduledoc """
  The `template` operator of a path condition (spec 056 S3,
  `contracts/path-templates.md`, FR-050 and FR-051).

  A template is literal segments and named parameters (`/a/{id}/b/{n}`).
  A parameter matches exactly one non-empty segment, matching is case
  sensitive, a trailing slash is ignored, and there are no catch-all
  segments. The matcher stays boolean (`Matching.evaluate/2` answers true
  or false); the values come from the same parser
  (`Operators.template_match/2`), percent-decoded.

  Pure: no database, no processes.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.Matching.Operators
  alias AlterneraProxy.Matching.PathTemplate

  defp condition(template),
    do: %{"type" => "path", "operator" => "template", "pattern" => template}

  defp request(path), do: %{method: "GET", path: path, host: "h", headers: %{}}

  defp matches?(template, path), do: Matching.evaluate(condition(template), request(path))

  # The contract's table: template, path, match, params.
  @table [
    {"/a/{id}", "/a/AB-12", true, %{"id" => "AB-12"}},
    {"/a/{id}", "/a/AB-12/", true, %{"id" => "AB-12"}},
    {"/a/{id}", "/a/", false, nil},
    {"/a/{id}", "/a/x/y", false, nil},
    {"/a/{id}/b/{n}", "/a/x%2Fy/b/3", true, %{"id" => "x/y", "n" => "3"}},
    {"/A/{id}", "/a/1", false, nil}
  ]

  test "path takes the template operator" do
    assert "template" in Conditions.operators("path")
  end

  describe "the contract's table" do
    for {template, path, match?, params} <- @table do
      @template template
      @path path
      @match match?
      @params params

      test "#{template} against #{path}" do
        assert matches?(@template, @path) == @match

        assert Matching.all?([condition(@template)], request(@path), []) == @match

        if @match do
          assert Operators.template_match(@path, @template) == {:ok, @params}
        else
          assert Operators.template_match(@path, @template) == :no_match
        end
      end
    end
  end

  describe "beyond the table" do
    test "a template with no parameter matches its literal path and gives no values" do
      assert matches?("/health", "/health")
      assert Operators.template_match("/health", "/health") == {:ok, %{}}
      refute matches?("/health", "/health/x")
    end

    test "a literal segment is compared whole, not as a prefix" do
      refute matches?("/a/{id}", "/ab/1")
      refute matches?("/a/{id}", "/a")
    end

    test "a parameter at the root" do
      assert Operators.template_match("/AB-12", "/{id}") == {:ok, %{"id" => "AB-12"}}
      refute matches?("/{id}", "/")
    end

    test "an empty segment in the middle does not match a parameter" do
      refute matches?("/a/{id}/b", "/a//b")
    end

    test "an encoded space and plus decode as a path does: %20 is a space, + stays" do
      assert Operators.template_match("/a/x%20y+z", "/a/{id}") == {:ok, %{"id" => "x y+z"}}
    end

    test "parsing outside the matcher caches nothing" do
      # Validation and the editor parse templates that may never be saved.
      template = "/typed/#{System.unique_integer([:positive])}/{id}"

      assert {:ok, _segments} = PathTemplate.parse(template)
      assert PathTemplate.names(template) == ["id"]
      assert :ets.lookup(:pipelines_cache, {:path_template, template}) == []

      assert {:ok, %{"id" => "1"}} =
               Operators.template_match(template |> String.replace("{id}", "1"), template)

      assert [_cached] = :ets.lookup(:pipelines_cache, {:path_template, template})
    end

    test "a stored template that does not parse matches nothing and warns once" do
      template = "/broken/#{System.unique_integer([:positive])}/{}"
      Logger.put_module_level(PathTemplate, :warning)
      on_exit(fn -> Logger.delete_module_level(PathTemplate) end)

      log =
        capture_log([level: :warning], fn ->
          assert Operators.template_match("/broken/1/x", template) == :no_match
          assert Operators.template_match("/broken/1/x", template) == :no_match
        end)

      assert [_once] = Regex.scan(~r/does not parse/, log)
      assert log =~ template
    end

    test "a segment that decodes to a control character does not match" do
      # Decoded, it would carry a line break or a NUL into a header or URL.
      for path <- ["/a/x%0d%0aSet-Cookie:%20a=b", "/a/x%0Ay", "/a/x%00y", "/a/x%7Fy", "/a/x%09y"] do
        refute matches?("/a/{id}", path), "#{path} matched"
        assert Operators.template_match(path, "/a/{id}") == :no_match
      end
    end

    test "a segment that does not decode to UTF-8 does not match" do
      # A variable or a recorded execution holds the value as JSON text.
      for path <- ["/a/x%FFy", "/a/%C3", "/a/%E2%82"] do
        refute matches?("/a/{id}", path), "#{path} matched"
      end

      assert Operators.template_match("/a/%E2%82%AC", "/a/{id}") == {:ok, %{"id" => "€"}}
    end

    test "a negated template condition inverts the match" do
      negated = Map.put(condition("/a/{id}"), "negate", true)
      assert Matching.evaluate(negated, request("/b/1"))
      refute Matching.evaluate(negated, request("/a/1"))
    end
  end
end
