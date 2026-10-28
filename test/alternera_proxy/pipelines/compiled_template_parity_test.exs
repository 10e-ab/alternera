defmodule AlterneraProxy.Pipelines.CompiledTemplateParityTest do
  @moduledoc """
  A path template matches the same requests compiled and interpreted (spec
  056 S3, FR-053, `contracts/path-templates.md`).

  The compiled clause head bakes the literal segments before the first
  parameter as a prefix (`{:starts_with, prefix}`, R8); the template itself
  stays a residual check, so the head only narrows. A new operator changes
  what a condition means, so `Matching.semantics_version/0` moves on and a
  module compiled under the old version runs interpreted until it is
  recompiled (the mechanism `Matching.SemanticsStampTest` pins).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Flow

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    :ok
  end

  @tenant "00000000-0000-0000-0000-000000000000"

  # A pipeline as the compiler takes it, with an Upstream pivot and no steps.
  defp pipeline(name, template, priority \\ 100) do
    legacy = %{
      "id" => Ecto.UUID.generate(),
      "name" => name,
      "enabled" => true,
      "priority" => priority,
      "host_pattern" => "*",
      "conditions" => [%{"type" => "path", "operator" => "template", "pattern" => template}],
      "on_receive" => [],
      "on_send" => []
    }

    legacy
    |> Map.drop(["on_receive", "on_send"])
    |> Map.merge(Flow.from_legacy(Map.put(legacy, "continue", false), true))
  end

  defp pipeline_struct(pipeline) do
    %{
      id: pipeline["id"],
      name: pipeline["name"],
      priority: pipeline["priority"],
      host_pattern: pipeline["host_pattern"],
      conditions: pipeline["conditions"],
      before: pipeline["before"] || [],
      implementation: pipeline["implementation"] || [],
      after: pipeline["after"] || [],
      on_error: pipeline["on_error"] || []
    }
  end

  defp interpreted(pipelines, request) do
    {:ok, _request, applied} =
      Pipelines.Evaluator.evaluate(
        request,
        @tenant,
        Enum.map(pipelines, &pipeline_struct/1),
        compiled_version_override: 0
      )

    Enum.map(applied, & &1.id)
  end

  defp compiled(pipelines, request) do
    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)

    case result.module_name.evaluate_cascade(request) do
      nil -> []
      {_transformed, matched} -> Enum.map(matched, & &1.id)
    end
  end

  defp request(path) do
    %{
      method: "GET",
      path: path,
      host: "example.com",
      headers: %{"host" => "example.com"},
      query_string: "",
      scheme: "https",
      port: 443,
      client_ip: "10.0.0.1",
      body: nil
    }
  end

  # The contract's table: template, path, match.
  @table [
    {"/a/{id}", "/a/AB-12", true},
    {"/a/{id}", "/a/AB-12/", true},
    {"/a/{id}", "/a/", false},
    {"/a/{id}", "/a/x/y", false},
    {"/a/{id}/b/{n}", "/a/x%2Fy/b/3", true},
    {"/A/{id}", "/a/1", false}
  ]

  describe "compiled = interpreted" do
    for {template, path, match?} <- @table do
      @template template
      @path path
      @match match?

      test "#{template} against #{path}" do
        p = pipeline("t", @template)
        expected = if @match, do: [p["id"]], else: []

        assert interpreted([p], request(@path)) == expected
        assert compiled([p], request(@path)) == expected
      end
    end

    test "the head's prefix narrows only: a prefix that matches with a template that does not" do
      # `/a/{id}/b` bakes the prefix `a/`; `/a/1/c` passes the head and the
      # residual template refuses it, falling through to the catch-all.
      narrow = pipeline("narrow", "/a/{id}/b", 10)
      wide = pipeline("wide", "/{x}/{y}/{z}", 100)

      for {path, expected} <- [{"/a/1/b", [narrow["id"]]}, {"/a/1/c", [wide["id"]]}] do
        assert interpreted([narrow, wide], request(path)) == expected
        assert compiled([narrow, wide], request(path)) == expected
      end
    end
  end

  describe "the compiled head" do
    test "bakes the literal segments before the first parameter; the template stays residual" do
      head =
        Matching.heads(
          [%{"type" => "path", "operator" => "template", "pattern" => "/erp/v1/parts/{id}"}],
          "*",
          slots: [:method, :path, :host, :port, :header, :query]
        )

      assert head.path == {:starts_with, "erp/v1/parts/"}
      refute MapSet.member?(head.covered, 0)
    end

    test "a template that starts with a parameter bakes no path" do
      head =
        Matching.heads(
          [%{"type" => "path", "operator" => "template", "pattern" => "/{id}/x"}],
          "*",
          slots: [:method, :path, :host, :port, :header, :query]
        )

      assert head.path == :any
      refute MapSet.member?(head.covered, 0)
    end
  end

  test "the template operator moved the matching semantics on past version 3" do
    # 3 is #306's `match_definitions/0`. A module compiled under 3 knows no
    # `template`, so it is refused and the tenant runs interpreted until it
    # is recompiled. (5 is the restricted Host field.)
    assert Matching.semantics_version() >= 4
  end
end
