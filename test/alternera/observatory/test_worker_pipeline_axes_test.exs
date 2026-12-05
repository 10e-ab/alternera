defmodule Alternera.Observatory.TestWorkerPipelineAxesTest do
  @moduledoc """
  The pipeline axes of a load run (spec 047, T080/T081): how a run config's
  `doors`, `pipeline_profiles`, `modes` and `preset` become the child runs'
  door × profile × mode combinations and labels.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Observatory
  alias Alternera.Observatory.TestWorker
  alias Alternera.Testing.PipelineProfiles

  # The test config logs nothing (`level: :none`); TestWorker's warnings are
  # let through for the call.
  defp warnings(fun) do
    Logger.put_module_level(TestWorker, :warning)
    on_exit(fn -> Logger.delete_module_level(TestWorker) end)
    capture_log([level: :warning], fun)
  end

  describe "pipeline_axes/1" do
    test "a run without pipeline keys has one axis, nil: today's run" do
      assert TestWorker.pipeline_axes(%{"protocols" => ["http"]}) == [nil]
    end

    test "without modes every profile runs interpreted, none included" do
      axes =
        TestWorker.pipeline_axes(%{
          "doors" => ["forward"],
          "pipeline_profiles" => ["none", "headers"]
        })

      assert axes == [
               %{door: "forward", profile: "none", mode: "interpreted"},
               %{door: "forward", profile: "headers", mode: "interpreted"}
             ]
    end

    test "unknown names are dropped with a warning, and a list left empty falls back to the default" do
      log =
        warnings(fn ->
          axes =
            TestWorker.pipeline_axes(%{
              "doors" => ["sideways"],
              "pipeline_profiles" => ["headers", "made_up"],
              "modes" => ["compiled"]
            })

          assert axes == [%{door: "forward", profile: "headers", mode: "compiled"}]
        end)

      assert log =~ ~s(unknown doors ["sideways"])
      assert log =~ ~s(running ["forward"] instead)
      assert log =~ ~s(unknown pipeline_profiles ["made_up"])
    end

    # A schedule saved before the body profiles were renamed still names the
    # old ones: it runs the baseline, and says so.
    test "a removed profile name falls back to none, with a warning" do
      log =
        warnings(fn ->
          assert TestWorker.pipeline_axes(%{"pipeline_profiles" => ["json_transform"]}) == [
                   %{door: "forward", profile: "none", mode: "interpreted"}
                 ]
        end)

      assert log =~ ~s(unknown pipeline_profiles ["json_transform"])
    end

    # Before the port runtime became the default, `@port` named it; the
    # plain name does now, so a job from then runs the same runtime.
    test "a guest profile named with @port runs as its plain name" do
      assert TestWorker.pipeline_axes(%{
               "pipeline_profiles" => ["javascript:full@port", "lua54:trivial@wasmex"]
             }) == [
               %{door: "forward", profile: "javascript:full", mode: "interpreted"},
               %{door: "forward", profile: "lua54:trivial@wasmex", mode: "interpreted"}
             ]
    end
  end

  describe "run_label/2" do
    test "a run without axes keeps its protocol" do
      assert TestWorker.run_label("http2", nil) == "http2"
    end

    test "a pipeline run is labelled as load_test.exs names its report" do
      axes = %{door: "reverse", profile: "script:full", mode: "compiled"}
      assert TestWorker.run_label("http2", axes) == "pl-script_full-reverse-compiled-http2"
    end

    test "a run on the stress tables gains -stress, as load_test.exs names it" do
      axes = %{door: "forward", profile: "script:stream", mode: "interpreted"}

      assert TestWorker.run_label("http", axes, "stress") ==
               "pl-script_stream-forward-interpreted-stress-http"

      assert TestWorker.run_label("http", axes, "shared") ==
               "pl-script_stream-forward-interpreted-http"
    end
  end

  test "pipeline-large runs the stress tables; the other presets the shared one" do
    for {name, preset} <- Observatory.presets() do
      assert Map.get(preset, "large_table") == if(name == "pipeline-large", do: "stress"), name
    end
  end

  describe "pipeline_profiles/0" do
    # A profile the load script installs but the Observatory does not list is
    # dropped from a run as unknown (`pipeline_axes/1`), which then runs
    # `none` in its place: `upstream` and `response_cache` never ran that way.
    test "names every profile the load script installs, and no other" do
      assert Enum.sort(Observatory.pipeline_profiles()) ==
               Enum.sort(PipelineProfiles.profiles())
    end
  end

  describe "presets" do
    test "every preset names only known protocols, doors, profiles and modes" do
      for {name, preset} <- Observatory.presets() do
        assert preset["protocols"] -- Observatory.protocols() == [], name
        assert preset["doors"] -- Observatory.load_doors() == [], name
        assert preset["pipeline_profiles"] -- Observatory.pipeline_profiles() == [], name
        assert preset["modes"] -- Observatory.pipeline_modes() == [], name
      end
    end

    test "expand_preset/1 fills in the preset's keys under the config's own" do
      expanded = Observatory.expand_preset(%{"preset" => "pipeline-smoke", "scenarios" => "1"})

      assert expanded["scenarios"] == "1"
      assert expanded["doors"] == ["forward", "reverse"]
      assert expanded["pipeline_profiles"] == ["none", "headers", "transform:full"]
    end

    test "every preset runs interpreted unless the trigger names its modes" do
      for {name, preset} <- Observatory.presets() do
        assert preset["modes"] == ["interpreted"], name
      end

      both = %{"preset" => "pipeline-smoke", "modes" => ["interpreted", "compiled"]}
      assert Observatory.expand_preset(both)["modes"] == ["interpreted", "compiled"]
    end

    test "no preset names scenarios: its runs take the configured ones, like any load run" do
      for {name, preset} <- Observatory.presets() do
        refute Map.has_key?(preset, "scenarios"), name
      end

      refute Map.has_key?(Observatory.expand_preset(%{"preset" => "pipeline-smoke"}), "scenarios")
    end

    test "every preset key is a run-config key, so the run chain forwards it" do
      for {_name, preset} <- Observatory.presets(), key <- Map.keys(preset) do
        assert key in Observatory.run_config_keys(), key
      end
    end
  end
end
