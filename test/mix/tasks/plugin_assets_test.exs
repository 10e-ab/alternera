defmodule Mix.Tasks.Alternera.PluginAssetsTest do
  @moduledoc """
  The two generated asset files (`mix alternera.plugin_assets`) are
  committed and must match this build: a package whose colocated hooks or
  classes the bundle would miss shows up here, not in a browser.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Alternera.PluginAssets

  test "the committed files are what the task would write" do
    {js, css} = PluginAssets.render()

    assert File.read!(PluginAssets.js_path()) == js,
           "#{PluginAssets.js_path()} is out of date: run mix alternera.plugin_assets"

    assert File.read!(PluginAssets.css_path()) == css,
           "#{PluginAssets.css_path()} is out of date: run mix alternera.plugin_assets"
  end

  test "the Map package's colocated hook is imported and its lib scanned" do
    {js, css} = PluginAssets.render()

    assert js =~ ~s|from "phoenix-colocated/alternera_plugin_map"|
    assert js =~ "export const pluginHooks = {"
    assert css =~ ~s|@source "../../packages/alternera_plugin_map/lib/**/*.ex";|
    assert css =~ ~s|@source "../../packages/alternera_plugin_editor/lib/**/*.ex";|
  end

  test "the registry names the package applications" do
    assert :alternera_plugin_map in AlterneraProxy.Plugins.package_apps()
    refute :alternera_proxy in AlterneraProxy.Plugins.package_apps()
  end
end
