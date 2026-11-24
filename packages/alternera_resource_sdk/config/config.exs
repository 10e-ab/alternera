import Config

# The proxy's own `config :ash` keys that change how a resource compiles or
# behaves, so the package's tests see what the proxy does.
config :ash,
  default_string_length_count: :codepoints,
  default_actions_require_atomic?: true,
  bulk_actions_default_to_errors?: true,
  policies: [no_filter_static_forbidden_reads?: false]

if config_env() == :test, do: import_config("test.exs")
