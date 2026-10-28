# alternera_plugin_command

The Command pipeline plugin (`AlterneraProxy.Plugins.Command`): a step that
calls an operation of a command plugin host, a program in any language that
speaks the plugin hosts' protocol. It is built on the plugin hosts'
runtime, `alternera_plugin_hosts`, and is experimental: installed only
while `:alternera_proxy, :experimental_plugins` is true.

The hosts are the installation's, configured under the package's own
application, with the program as given:

    config :alternera_plugin_command,
      hosts: [%{name: "pricing", executable: "/opt/pricing/bin/host", protocol: :msgpack, tenants: ["…"]}]

The package's application starts a `PluginHosts.Supervisor` for the
Command kind. The step editor is `Plugins.Command.Editor`. `test/` here
checks the contract with the SDK's kit; the proxy's
`command_run_test.exs` runs a step against a real command host. The
internals section is `docs/internals.adoc`.
