defmodule AlterneraProxy.Pipelines.ContextReadsTest do
  @moduledoc """
  Reading context (spec 063 FR-022): `${context.<name>}` and
  `${context.<name>.<path>}` in a template, a `context` condition with the
  `var` operators, and Lua's `context` table, a copy (C15, C20, C21, C22).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Plugins.Location
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.Plugins.Template

  @context %{"request_id" => "r1", "doc" => %{"a" => [10, 20]}}

  defp view, do: Map.put(Location.empty_view(), :context, @context)

  describe "templates" do
    test "a value, a value inside it, missing as nothing" do
      assert Template.resolve("id=${context.request_id}", view()) == "id=r1"
      assert Template.resolve("${context.doc.a.1}", view()) == "20"
      assert Template.resolve(~s({"doc":${context.doc}}), view()) == ~s({"doc":{"a":[10,20]}})
      assert Template.resolve("[${context.missing}]", view()) == "[]"
      assert Template.resolve("[${context.request_id}]", Location.empty_view()) == "[]"
    end

    test "beside input and step outputs in one template" do
      view = view() |> Map.put(:input, %{"lang" => "sv"})
      assert Template.resolve("${input.lang}/${context.request_id}", view) == "sv/r1"
    end
  end

  describe "the context condition" do
    defp holds?(condition, context \\ @context),
      do: Matcher.node_matches?([Map.put(condition, "type", "context")], %{context: context})

    test "the var operators, with a path" do
      assert holds?(%{"name" => "request_id", "operator" => "equals", "value" => "r1"})
      refute holds?(%{"name" => "request_id", "operator" => "equals", "value" => "r2"})
      assert holds?(%{"name" => "doc", "path" => "a.0", "operator" => "equals", "value" => "10"})
      assert holds?(%{"name" => "request_id", "operator" => "exists"})
    end

    test "a value not written is absent (D18)" do
      refute holds?(%{"name" => "missing", "operator" => "exists"})
      refute holds?(%{"name" => "request_id", "operator" => "exists"}, nil)
    end
  end

  describe "Lua's context" do
    defp run(source, view) do
      {:ok, opts} =
        Script.init(%{
          "direction" => "request",
          "language" => "lua",
          "source" => source,
          "target" => %{"in" => "vars", "name" => "out"}
        })

      context = %{
        tenant_id: "00000000-0000-0000-0000-000000000000",
        pipeline_id: "00000000-0000-0000-0000-000000000001",
        pipeline_name: "context",
        step: 1,
        phase: :request,
        view: view
      }

      Script.run(nil, opts, context, [])
    end

    test "reads the values the pipeline sees" do
      assert {:ok, nil, _summary, %{values: %{"body" => "r1/20"}}} =
               run(~s|return context.request_id .. "/" .. context.doc.a[2]|, view())
    end

    test "is empty without context, and a change to it stays in the script (C22)" do
      assert {:ok, nil, _summary, %{values: %{"body" => "none"}}} =
               run(
                 ~s|if context.request_id == nil then return "none" end return "x"|,
                 Location.empty_view()
               )

      assert {:ok, nil, _summary, %{values: %{"body" => "y"}}} =
               run(~s|context.request_id = "y" return context.request_id|, view())
    end
  end
end
