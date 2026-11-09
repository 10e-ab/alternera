defmodule AlterneraProxy.Plugins.ScriptDeclaredOutputsTest do
  @moduledoc """
  A Script step's declared named values (`"outputs"`,
  `Script.DeclaredOutputs`): the setting's check, the keys a later step is
  offered, and the warnings where the declaration and the source disagree.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.Plugins.Script.DeclaredOutputs

  defp settings(outputs, source \\ "outputs.sum = 1\nreturn nil") do
    %{"direction" => "request", "source" => source, "outputs" => outputs}
  end

  defp entry(name, type \\ "text"), do: %{"name" => name, "type" => type, "description" => ""}

  describe "the setting" do
    test "a list of entries, an empty list and none are valid" do
      assert {:ok, _opts} = Script.init(settings([entry("sum", "number")]))
      assert {:ok, _opts} = Script.init(settings([%{"name" => "sum"}]))
      assert {:ok, _opts} = Script.init(settings([]))
      assert {:ok, _opts} = Script.init(Map.delete(settings(nil), "outputs"))
    end

    test "each problem is refused, all at once, naming the entry" do
      assert {:error, messages} =
               Script.init(
                 settings([
                   entry("2nd"),
                   entry("end"),
                   entry("kind", "date"),
                   entry(""),
                   %{"name" => "x", "default" => 1},
                   entry("ok"),
                   entry("ok", "number")
                 ])
               )

      assert messages == [
               "Script outputs: entry 1 (2nd): a name needs a letter or _ first, then letters, digits and _ (at most 64)",
               "Script outputs: entry 2 (end): the name end is a Lua keyword, which outputs.end cannot name",
               "Script outputs: entry 3 (kind): the type is text, number, boolean or json",
               "Script outputs: entry 4: the name is empty",
               "Script outputs: entry 5 (x): unknown key(s) default",
               "Script outputs: entry 7 (ok): declared twice"
             ]
    end

    test "at most 32 entries, and a list it must be" do
      too_many = for index <- 1..33, do: entry("v#{index}")

      assert {:error, ["Script outputs: a step declares at most 32 named values"]} =
               Script.init(settings(too_many))

      assert {:error, ["Script outputs must be a list of named values"]} =
               Script.init(settings(%{"sum" => "text"}))

      assert {:error, ["Script outputs: entry 1: a named value is an object with a name"]} =
               Script.init(settings(["sum"]))
    end
  end

  describe "the keys a later step is offered" do
    test "the declared names when there are any, else what the source assigns" do
      assert Script.output_keys(settings([entry("total"), entry("count")])) ==
               %{"outputs" => ["total", "count"]}

      assert Script.output_keys(settings([])) == %{"outputs" => ["sum"]}
      assert Script.output_keys(settings(nil, "return 1")) == %{}
    end
  end

  describe "warnings" do
    test "an assigned name not declared, a declared name not assigned" do
      assert DeclaredOutputs.warnings(settings([entry("total")], "outputs.sum = 1")) == [
               "assigns output sum, which is not declared",
               "declared output total is assigned nowhere"
             ]

      assert DeclaredOutputs.warnings(settings([entry("sum")])) == []
    end

    test "without a declaration, one nudge when the source assigns any" do
      assert DeclaredOutputs.warnings(settings(nil)) ==
               ["declares no outputs; declare them to list and rename them"]

      assert DeclaredOutputs.warnings(settings(nil, "return 1")) == []
    end

    test "a Copy row's name the script neither declares nor assigns, once each" do
      copy = fn key ->
        %{"output" => "outputs", "key" => key, "to" => %{"in" => "vars", "name" => "x"}}
      end

      declared =
        settings([entry("sum")])
        |> Map.put("targets", [
          copy.("sum"),
          copy.("summ"),
          copy.("summ"),
          %{"output" => "outputs", "to" => %{"in" => "vars", "name" => "all"}}
        ])

      assert DeclaredOutputs.copied_unknown(declared) == ["summ"]

      assert "copies output summ, which the script neither declares nor assigns" in DeclaredOutputs.warnings(
               declared
             )

      # An assigned name is known without a declaration.
      assigned = settings(nil) |> Map.put("targets", [copy.("sum"), copy.("other")])
      assert DeclaredOutputs.copied_unknown(assigned) == ["other"]

      # A script naming nothing it can be compared with is left alone: it
      # may set its names another way.
      unread =
        settings(nil, ~s(outputs["x-y"] = 1\nreturn nil)) |> Map.put("targets", [copy.("x-y")])

      assert DeclaredOutputs.copied_unknown(unread) == []
    end

    test "the rename they point at: exactly one of each" do
      assert DeclaredOutputs.suggested_rename(settings([entry("total")], "outputs.sum = 1")) ==
               {"total", "sum"}

      assert DeclaredOutputs.suggested_rename(
               settings([entry("total")], "outputs.sum = 1\noutputs.n = 2")
             ) == nil

      assert DeclaredOutputs.suggested_rename(settings([entry("sum")])) == nil
      assert DeclaredOutputs.suggested_rename(settings(nil)) == nil
    end

    test "a rename in the list: one entry's name changed in place" do
      before = settings([entry("total"), entry("n")])

      assert DeclaredOutputs.renamed(before, settings([entry("sum"), entry("n")])) ==
               {"total", "sum"}

      assert Script.output_renames(before, settings([entry("sum"), entry("n")])) ==
               [{"outputs", "total", "sum"}]

      # Added, removed, two at once, half typed, swapped onto another's name.
      for later <- [
            [entry("total"), entry("n"), entry("x")],
            [entry("total")],
            [entry("a"), entry("b")],
            [entry("2"), entry("n")],
            [entry("n"), entry("n")]
          ] do
        assert DeclaredOutputs.renamed(before, settings(later)) == nil
      end

      assert DeclaredOutputs.renamed(settings(nil), settings([entry("sum")])) == nil
    end

    test "a save goes through with them, each named by its section and step" do
      step = fn id, settings ->
        %{"id" => id, "plugin" => "script", "settings" => Map.delete(settings, "direction")}
      end

      lists = %{
        "before" => [
          step.("declared", settings([entry("total")], "outputs.sum = 1\nreturn nil")),
          step.("undeclared", settings(nil)),
          step.("fine", settings([entry("sum")]))
        ]
      }

      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(lists, %{}, private?: true)

      assert warnings == [
               "before step declared: assigns output sum, which is not declared",
               "before step declared: declared output total is assigned nowhere",
               "before step undeclared: declares no outputs; declare them to list and rename them"
             ]
    end
  end
end
