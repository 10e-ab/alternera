defmodule AlterneraPluginScript.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_script,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hooks, if it ever
      # has any (`_build/<env>/phoenix-colocated/alternera_plugin_script/`),
      # which the proxy's `mix alternera.plugin_assets` imports into its bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # `:xmerl` for `xml.decode` (`Script.Xml`, `:xmerl_sax_parser`).
  def application do
    [extra_applications: [:logger, :xmerl]]
  end

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      {:jason, "~> 1.2"},
      # Lua 5.3 in pure Erlang: a script cannot take the VM down.
      {:luerl, "~> 1.5"}
    ]
  end
end
