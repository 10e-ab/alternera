defmodule Mix.Tasks.Alternera.PluginAssetsTest do
  @moduledoc """
  The two generated asset files (`mix alternera.plugin_assets`) are git-ignored
  build output, so what is checked is what the task would write: a package whose
  colocated hooks or classes the bundle would miss shows up here, not in a browser.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.PluginRegistry
  alias Mix.Tasks.Alternera.PluginAssets

  # `mix test` compiles the dependencies first, and the Map package's LiveView
  # compiler writes its colocated output then; without it the render would leave
  # the package out.
  test "the Map package's colocated output exists" do
    manifest =
      Path.join([
        Mix.Project.build_path(),
        "phoenix-colocated",
        "alternera_plugin_map",
        "index.js"
      ])

    assert File.exists?(manifest),
           "#{manifest} is missing: the Map package compiled without the phoenix_live_view compiler"
  end

  test "the JS lists the packages it is given" do
    js = PluginAssets.render_js([:alternera_plugin_editor])

    assert js =~ ~s|import { hooks as alternera_plugin_editor } from|
    assert PluginAssets.render_js([]) =~ "export const pluginHooks = {"
  end

  test "the Map package's colocated hook is imported and its lib scanned" do
    {js, css} = PluginAssets.render()

    assert js =~ ~s|from "phoenix-colocated/alternera_plugin_map"|
    assert js =~ "export const pluginHooks = {"
    assert css =~ ~s|@source "../../packages/alternera_plugin_map/lib/**/*.ex";|
    # The editor contract comes from the SDK's repository, wherever its
    # checkout is.
    assert css =~ ~r|@source "[^"]*/alternera_plugin_editor/lib/\*\*/\*\.ex";|

    # The colocated output is this build's, the proxy's own included: a
    # `_build/*` glob makes Tailwind walk the whole project.
    build = Path.basename(Mix.Project.build_path())
    assert css =~ ~s|@source "../../_build/#{build}/phoenix-colocated/alternera/*/";|
    assert css =~ ~s|@source "../../_build/#{build}/phoenix-colocated/alternera_plugin_map/*/";|
    refute css =~ ~s|@source "../../_build/*|
  end

  test "the registry names the package applications" do
    assert :alternera_plugin_map in PluginRegistry.package_apps()
    refute :alternera in PluginRegistry.package_apps()
  end
end
