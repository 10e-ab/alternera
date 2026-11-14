defmodule AlterneraProxy.Plugins.Configuration.StepDefaultsTest do
  @moduledoc """
  Per-plugin step defaults (`plugins.<id>.step_defaults` on a Configuration
  step): checked when saved, kept out of the `plugin_settings` directive,
  read from a pipeline's unconditional Configuration steps (the last one
  winning, key by key), written into new steps only, and the steps a
  changed default would change listed for the review.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Plugins.Configuration
  alias AlterneraProxy.Plugins.Configuration.PluginSettings
  alias AlterneraProxy.Plugins.Configuration.StepDefaults

  defp config(plugins, extra \\ %{}),
    do: Map.merge(%{"plugin" => "configuration", "settings" => %{"plugins" => plugins}}, extra)

  defp defaults(id, values), do: %{id => %{"step_defaults" => values}}

  describe "the step_defaults key" do
    test "is checked and left out of the values the directive carries" do
      plugins = %{
        "fail" => %{
          "status" => 418,
          "step_defaults" => %{"on_error" => "continue", "timeout_ms" => 8000}
        }
      }

      assert {%{"fail" => %{"status" => 418}}, []} = PluginSettings.parse(plugins)

      assert PluginSettings.step_defaults(plugins) == %{
               "fail" => %{"on_error" => "continue", "timeout_ms" => 8000}
             }

      assert {:ok, overrides} = Configuration.init(%{"plugins" => plugins})
      assert overrides.plugin_settings == %{"fail" => %{"status" => 418}}
    end

    test "any installed plugin may have them, one with no configurable fields too" do
      plugins = defaults("rewrite", %{"timeout_ms" => 500})

      assert {%{}, []} = PluginSettings.parse(plugins)
      assert {:ok, overrides} = Configuration.init(%{"plugins" => plugins})
      refute Map.has_key?(overrides, :plugin_settings)
      assert PluginSettings.step_defaults(plugins) == %{"rewrite" => %{"timeout_ms" => 500}}
    end

    test "a value out of range, an unknown policy or key is refused" do
      assert {%{}, [message]} =
               PluginSettings.parse(defaults("fail", %{"timeout_ms" => 600_001}))

      assert message =~ "plugins.fail.step_defaults: timeout_ms must be"

      assert {%{}, [message]} = PluginSettings.parse(defaults("fail", %{"on_error" => "retry"}))
      assert message =~ ~s(on_error must be "continue" or "fail")

      assert {%{}, [message]} = PluginSettings.parse(defaults("fail", %{"retries" => 2}))
      assert message =~ "holds only on_error and timeout_ms, not retries"

      assert {%{}, [_message]} = PluginSettings.parse(defaults("fail", "continue"))

      assert {:error, _messages} =
               Configuration.init(%{"plugins" => defaults("fail", %{"timeout_ms" => 0})})
    end

    test "the description names them" do
      assert Configuration.describe(%{
               "plugins" => defaults("fail", %{"on_error" => "continue", "timeout_ms" => 900})
             }) == "fail new steps on error continue and timeout 900 ms"
    end
  end

  describe "of_flow/1" do
    test "reads unconditional Configuration steps, the last winning key by key" do
      pipeline = %{
        "before" => [
          config(defaults("fail", %{"on_error" => "continue", "timeout_ms" => 1000})),
          %{
            "type" => "try",
            "steps" => [config(defaults("fail", %{"timeout_ms" => 2000}))],
            "catches" => [
              %{"when" => [], "steps" => [config(defaults("fail", %{"timeout_ms" => 3}))]}
            ]
          },
          %{
            "type" => "choice",
            "branches" => [
              %{"when" => [], "steps" => [config(defaults("fail", %{"timeout_ms" => 4}))]}
            ],
            "otherwise" => []
          },
          config(defaults("fail", %{"timeout_ms" => 5}), %{"enabled" => false})
        ],
        "on_error" => [config(defaults("fail", %{"timeout_ms" => 6}))]
      }

      assert StepDefaults.of_flow(pipeline) == %{
               "fail" => %{"on_error" => "continue", "timeout_ms" => 2000}
             }
    end

    test "Implementation and After come after Before" do
      pipeline = %{
        "before" => [config(defaults("fail", %{"timeout_ms" => 1}))],
        "after" => [config(defaults("fail", %{"timeout_ms" => 2}))]
      }

      assert StepDefaults.of_flow(pipeline) == %{"fail" => %{"timeout_ms" => 2}}
    end
  end

  describe "stamp/2" do
    test "fills a new step's timeout and replaces the plugin's own On error" do
      d = %{"fail" => %{"on_error" => "continue", "timeout_ms" => 8000}}
      step = %{"plugin" => "fail", "settings" => %{}}

      assert StepDefaults.stamp(step, d) ==
               Map.merge(step, %{"on_error" => "continue", "timeout_ms" => 8000})

      # A value the step was given is its own.
      own = Map.merge(step, %{"on_error" => "continue", "timeout_ms" => 10})

      assert StepDefaults.stamp(own, %{"fail" => %{"on_error" => "fail", "timeout_ms" => 9}}) ==
               own

      # Another plugin's defaults, and a container, leave it.
      assert StepDefaults.stamp(step, %{"request" => %{"timeout_ms" => 1}}) == step
      choice = %{"type" => "choice", "branches" => [], "otherwise" => []}
      assert StepDefaults.stamp(choice, d) == choice
    end

    test "a step that stores no On error takes the default, whatever the plugin's own" do
      # Set continues on its own; a Set step typed in the Text layout or
      # written through MCP stores no on_error at all.
      assert Step.initial_policy("set") == "continue"
      typed = %{"plugin" => "set", "settings" => %{}}

      assert StepDefaults.stamp(typed, %{"set" => %{"on_error" => "fail"}}) == typed

      assert StepDefaults.stamp(typed, %{"set" => %{"on_error" => "continue"}}) ==
               Map.put(typed, "on_error", "continue")

      # From the palette it holds Set's own, which the default replaces.
      palette = Map.put(typed, "on_error", "continue")
      assert StepDefaults.stamp(palette, %{"set" => %{"on_error" => "fail"}}) == typed

      # A fail the author wrote out differs from Set's own, and stays.
      written = Map.put(typed, "on_error", "fail")
      assert StepDefaults.stamp(written, %{"set" => %{"on_error" => "continue"}}) == written
    end

    test "with no default, a step that stores no On error starts with its plugin's own" do
      typed = %{"plugin" => "set", "settings" => %{}}
      assert StepDefaults.stamp(typed, %{}) == Map.put(typed, "on_error", "continue")

      # A plugin that fails on its own: fail is stored as no key.
      script = %{"plugin" => "script", "settings" => %{}}
      assert StepDefaults.stamp(script, %{}) == script

      # An On error the author wrote stays.
      written = Map.put(typed, "on_error", "fail")
      assert StepDefaults.stamp(written, %{}) == written
      assert StepDefaults.stamp_all([written], %{}) == [written]

      # A write through MCP: only the steps new against the stored pipeline.
      stored = %{"before" => [Map.put(typed, "id", "old")]}

      changes = %{
        "before" => [Map.put(typed, "id", "old"), Map.put(typed, "id", "new")]
      }

      assert %{"before" => [old, new]} = StepDefaults.stamp_new(changes, stored)
      refute Map.has_key?(old, "on_error")
      assert new["on_error"] == "continue"
    end

    test "stamp_new/2 leaves a step the stored pipeline holds" do
      stored = %{"before" => [%{"id" => "old", "plugin" => "fail", "settings" => %{}}]}

      changes = %{
        before: [
          config(defaults("fail", %{"timeout_ms" => 700})),
          %{"id" => "old", "plugin" => "fail", "settings" => %{}},
          %{"plugin" => "fail", "settings" => %{}}
        ]
      }

      assert %{before: [_config, old, new]} = StepDefaults.stamp_new(changes, stored)
      refute Map.has_key?(old, "timeout_ms")
      assert new["timeout_ms"] == 700

      # A new pipeline: every step is new; sections not given are kept.
      assert %{before: [_config, %{"timeout_ms" => 700}, %{"timeout_ms" => 700}]} =
               StepDefaults.stamp_new(changes, nil)

      assert StepDefaults.stamp_new(%{name: "x"}, stored) == %{name: "x"}
    end

    test "stamp_ids/2 stamps the steps it names, from the pipeline's own defaults" do
      pipeline = %{
        "before" => [
          config(defaults("fail", %{"timeout_ms" => 700})),
          %{"id" => "named", "plugin" => "fail", "settings" => %{}},
          %{"id" => "other", "plugin" => "fail", "settings" => %{}}
        ]
      }

      assert %{"before" => [_config, named, other]} =
               StepDefaults.stamp_ids(pipeline, MapSet.new(["named"]))

      assert named["timeout_ms"] == 700
      refute Map.has_key?(other, "timeout_ms")
      assert StepDefaults.stamp_ids(pipeline, MapSet.new()) == pipeline
    end
  end

  describe "the editing document" do
    test "a node inserted into a draft takes the pipeline's defaults" do
      doc =
        Document.from_stored(%{
          "name" => "p",
          "before" => [
            config(defaults("fail", %{"on_error" => "continue", "timeout_ms" => 4000}))
          ],
          "implementation" => [%{"type" => "continue"}]
        })

      op = %{
        "type" => "insert_node",
        "list" => "before",
        "index" => 1,
        "node" => %{"plugin" => "fail", "settings" => %{"status" => 418}}
      }

      assert {:ok, doc, applied} = Document.apply(doc, op)
      assert %{"on_error" => "continue", "timeout_ms" => 4000} = applied["node"]
      assert %{"on_error" => "continue", "timeout_ms" => 4000} = Enum.at(doc["before"], 1)
    end
  end

  describe "holders/3" do
    test "ticks steps on the previous default or none, lists others unticked" do
      pipeline = %{
        "before" => [
          %{"id" => "none", "plugin" => "fail", "settings" => %{}},
          %{"id" => "old", "plugin" => "fail", "settings" => %{}, "timeout_ms" => 1000},
          %{"id" => "own", "plugin" => "fail", "settings" => %{}, "timeout_ms" => 50},
          %{"id" => "new", "plugin" => "fail", "settings" => %{}, "timeout_ms" => 2000},
          %{"id" => "other", "plugin" => "request", "settings" => %{}}
        ]
      }

      holders =
        StepDefaults.holders(pipeline, "fail", {%{"timeout_ms" => 1000}, %{"timeout_ms" => 2000}})

      assert Enum.map(holders, &{&1.id, &1.ticked}) == [
               {"none", true},
               {"old", true},
               {"own", false}
             ]

      applied =
        StepDefaults.apply_to(pipeline, MapSet.new(["none", "old"]), ["timeout_ms"], %{
          "timeout_ms" => 2000
        })

      assert Enum.map(applied["before"], &{&1["id"], &1["timeout_ms"]}) == [
               {"none", 2000},
               {"old", 2000},
               {"own", 50},
               {"new", 2000},
               {"other", nil}
             ]
    end

    test "On error compares as it acts: a stored fail is no key" do
      pipeline = %{
        "before" => [
          %{"id" => "fails", "plugin" => "fail", "settings" => %{}},
          %{"id" => "goes_on", "plugin" => "fail", "settings" => %{}, "on_error" => "continue"}
        ]
      }

      holders =
        StepDefaults.holders(
          pipeline,
          "fail",
          {%{"on_error" => "fail"}, %{"on_error" => "continue"}}
        )

      assert Enum.map(holders, &{&1.id, &1.ticked}) == [{"fails", true}]
      assert StepDefaults.holders(pipeline, "fail", {%{}, %{}}) == []
    end
  end
end
