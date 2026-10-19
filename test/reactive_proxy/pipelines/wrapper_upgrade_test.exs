defmodule ReactiveProxy.Pipelines.WrapperUpgradeTest do
  @moduledoc """
  `Pipelines.WrapperUpgrade` (spec 059 Q10): a pipeline written before
  wrapper parameters is upgraded (expected values become parameters of
  kind `wrapper`, the `provided` location `wrapper` when written and
  `input` when read), and Lua's `provided` global is renamed only where
  a script indexes it: never in a string, a comment or a field, and not
  in a script that declares its own.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.WrapperUpgrade

  Code.require_file("priv/repo/migrations/20261019165432_pipeline_wrapper_parameters.exs")
  @migration ReactiveProxy.Repo.Migrations.PipelineWrapperParameters

  # Nodes written before Q10, every rule once.
  @legacy [
    %{
      "id" => "lua",
      "plugin" => "script",
      "settings" => %{
        "source" =>
          ~S|local s = "Not provided." -- provided.x| <>
            "\nreturn provided.health, provided[\"path\"]",
        "targets" => [%{"output" => "body", "to" => %{"in" => "provided", "name" => "health"}}]
      }
    },
    %{
      "id" => "edges",
      "plugin" => "script",
      "settings" => %{
        "source" =>
          "local s = [==[ provided.c ]==] .. provided . d\n--[[ provided.a ]]\n" <>
            "t.provided.x = 1\nlocal k = {provided = 1}\nreturn provided[\"e\"]"
      }
    },
    %{
      "id" => "own",
      "plugin" => "script",
      "settings" => %{"source" => "local provided = {}\nreturn provided.x"}
    },
    %{
      "id" => "text",
      "plugin" => "rewrite",
      "settings" => %{
        "source" => "kept provided.as text",
        "value" => "${provided.health.a}",
        "from" => %{"in" => "provided", "name" => "path", "path" => "x"},
        "target" => %{"in" => "provided", "name" => "path", "path" => "y"}
      }
    },
    %{
      "type" => "choice",
      "id" => "c",
      "branches" => [%{"when" => [%{"type" => "provided", "name" => "health"}], "steps" => []}]
    }
  ]

  defp rename(source), do: WrapperUpgrade.rename_lua_global(source, "provided", "input")

  describe "rename_lua_global/3" do
    test "an indexed global is renamed" do
      assert rename("for _, d in ipairs(provided.health or {}) do end") ==
               "for _, d in ipairs(input.health or {}) do end"

      assert rename(~S|local p = provided["path"]|) == ~S|local p = input["path"]|
      assert rename("return 'a' .. provided . path") == "return 'a' .. input . path"
    end

    test "strings, comments and fields are left as they are" do
      for source <- [
            ~S|return "Not provided."|,
            "return 'x provided.y'",
            "-- provided.x",
            "--[[ provided.a ]] return 1",
            "local s = [==[ provided.c ]==]",
            "t.provided.x = 1",
            "if provided == nil then end"
          ] do
        assert rename(source) == source, source
      end
    end

    test "a table's key is no declaration of its own" do
      assert rename("local t = {provided = 1}\nreturn provided.x") ==
               "local t = {provided = 1}\nreturn input.x"
    end

    test "a script that declares or assigns its own is left as it is" do
      for source <- ["local provided = {}; provided.x = 1", "provided = {}; return provided.x"] do
        assert rename(source) == source, source
      end
    end

    test "uses_lua_global?/2: indexed or bare, never a field, a key, a string or its own" do
      assert WrapperUpgrade.uses_lua_global?("return provided.x", "provided")
      assert WrapperUpgrade.uses_lua_global?("return f(provided)", "provided")

      for source <- [
            ~S|return "provided.x"|,
            "return t.provided",
            "return {provided = 1}",
            "local provided = {}; return f(provided)",
            nil
          ] do
        refute WrapperUpgrade.uses_lua_global?(source, "provided"), inspect(source)
      end
    end
  end

  test "upgrade/1 turns an old wrapper and endpoint into wrapper parameters" do
    wrapper = %{
      "name" => "health",
      "parameters" => [%{"name" => "region"}],
      "expects" => [%{"name" => "health", "type" => "json", "required" => true}],
      "after" => [
        %{
          "id" => "s",
          "plugin" => "script",
          "settings" => %{
            "source" => "return json.encode(provided.health)",
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "x"}}]
          }
        },
        %{
          "type" => "choice",
          "id" => "c",
          "branches" => [
            %{"when" => [%{"type" => "provided", "name" => "health"}], "steps" => []}
          ]
        },
        %{
          "id" => "r",
          "plugin" => "rewrite",
          "settings" => %{
            "value" => "${provided.health}",
            "from" => %{"in" => "provided", "name" => "health", "path" => "a"}
          }
        }
      ]
    }

    upgraded = WrapperUpgrade.upgrade(wrapper)

    refute Map.has_key?(upgraded, "expects")

    assert upgraded["parameters"] == [
             %{"name" => "region"},
             %{"name" => "health", "type" => "json", "required" => true, "kind" => "wrapper"}
           ]

    [script, choice, rewrite] = upgraded["after"]
    assert script["settings"]["source"] == "return json.encode(input.health)"
    assert [%{"when" => [%{"type" => "input", "name" => "health"}]}] = choice["branches"]
    assert rewrite["settings"]["value"] == "${input.health}"
    assert rewrite["settings"]["from"] == %{"in" => "input", "name" => "health", "path" => "a"}

    endpoint = %{
      "implementation" => [
        %{
          "id" => "s",
          "plugin" => "script",
          "settings" => %{
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "provided", "name" => "health"}}
            ],
            "target" => %{"in" => "provided", "name" => "path", "path" => "x"}
          }
        }
      ]
    }

    [step] = WrapperUpgrade.upgrade(endpoint)["implementation"]
    assert [%{"to" => %{"in" => "wrapper", "name" => "health"}}] = step["settings"]["targets"]
    assert step["settings"]["target"] == %{"in" => "wrapper", "name" => "path"}
  end

  test "the migration's frozen copy of the rules gives what upgrade/1 gives" do
    assert @migration.rewrite_up(@legacy) ==
             WrapperUpgrade.upgrade(%{"after" => @legacy})["after"]
  end

  test "only a Script step's source is Lua: another node's source text is left as it is" do
    [lua, edges, own, text, _choice] = WrapperUpgrade.upgrade(%{"after" => @legacy})["after"]

    assert edges["settings"]["source"] ==
             "local s = [==[ provided.c ]==] .. input . d\n--[[ provided.a ]]\n" <>
               "t.provided.x = 1\nlocal k = {provided = 1}\nreturn input[\"e\"]"

    assert lua["settings"]["source"] =~ ~S|return input.health, input["path"]|
    assert lua["settings"]["source"] =~ ~S|"Not provided." -- provided.x|
    assert own["settings"]["source"] == "local provided = {}\nreturn provided.x"
    assert text["settings"]["source"] == "kept provided.as text"
    assert text["settings"]["value"] == "${input.health.a}"
    assert text["settings"]["target"] == %{"in" => "wrapper", "name" => "path"}
  end
end
