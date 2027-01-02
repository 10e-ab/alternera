# The first-party packages that live in repositories of their own, built into
# every installation. A plain data file, read by mix.exs (`package_dep/1`),
# of the shape config/plugins.exs has (docs/WRITING_PLUGINS.md).
#
# Each dep is taken from Hex at its requirement, or from a checkout when the
# env var its `checkout:` names holds one (an absolute path): `"ENV"` is the
# package's own repository, `{"ENV", :subdir}` a repository holding several
# packages, each in a directory named after it. Other options go to the dep
# as they are. A first-party package is turned off in the UI, not removed.
%{
  deps: [
    # Currencies, exchange rates, units of measure and VAT codes
    # (github.com/10e-ab/alternera-finance): hosted only when
    # `:resource_domains` lists `Alternera.Resources.Finance`.
    {:alternera_resources_finance, "~> 0.9.1", checkout: "ALTERNERA_FINANCE_PATH"},
    # The queue plugins (github.com/10e-ab/alternera-anypoint-mq,
    # github.com/10e-ab/alternera-sqs).
    {:alternera_plugin_anypoint_mq, "~> 0.9.2", checkout: "ALTERNERA_ANYPOINT_MQ_PATH"},
    {:alternera_plugin_sqs, "~> 0.9.3", checkout: "ALTERNERA_SQS_PATH"},
    # The plugin hosts' runtime and the Camel and Command steps on it
    # (github.com/10e-ab/alternera-camel). In a checkout the Camel package's
    # host is built there (`alternera_plugin_camel/build_hosts.sh`), and the
    # host tests run it.
    {:alternera_plugin_hosts, "~> 0.9.6", checkout: {"ALTERNERA_CAMEL_PATH", :subdir}},
    {:alternera_plugin_camel, "~> 0.9.6", checkout: {"ALTERNERA_CAMEL_PATH", :subdir}},
    {:alternera_plugin_command, "~> 0.9.6", checkout: {"ALTERNERA_CAMEL_PATH", :subdir}},
    # The WebAssembly framework and the language steps on it
    # (github.com/10e-ab/alternera-wasm). Overridden: in a checkout they name
    # each other by path.
    {:alternera_plugin_wasm_framework, "~> 0.9.10",
     checkout: {"ALTERNERA_WASM_PATH", :subdir}, override: true},
    {:alternera_plugin_javascript, "~> 0.9.10",
     checkout: {"ALTERNERA_WASM_PATH", :subdir}, override: true},
    {:alternera_plugin_lua54, "~> 0.9.10",
     checkout: {"ALTERNERA_WASM_PATH", :subdir}, override: true},
    {:alternera_plugin_wasm_module, "~> 0.9.10",
     checkout: {"ALTERNERA_WASM_PATH", :subdir}, override: true}
  ]
}
