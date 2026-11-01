# Copy to config/plugins.exs in the proxy's checkout. The path is from there.
import Config

config :alternera_proxy, :plugins, [MyScript.Plugin]

config :alternera_proxy, :plugin_deps, [{:my_script, path: "examples/my_script"}]
