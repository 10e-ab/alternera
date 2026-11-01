defmodule MyScript.MixProject do
  use Mix.Project

  def project do
    [
      app: :my_script,
      version: "2.0.0",
      elixir: "~> 1.19",
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger]]

  # The SDK by path, since this project sits in the proxy's repository. A
  # project of your own names them by git: see docs/WRITING_PLUGINS.md.
  defp deps do
    [
      {:alternera_plugin_sdk, path: "../../packages/alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../../packages/alternera_plugin_editor"},
      {:my_script_core, path: "vendor/my_script_core", manager: :rebar3},
      {:gleam_stdlib, "~> 1.0", manager: :rebar3}
    ]
  end
end
