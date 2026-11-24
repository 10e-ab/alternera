import Config

# The proxy's `config :ash` keys, so a resource behaves as it will inside
# the proxy.
config :ash,
  default_string_length_count: :codepoints,
  default_actions_require_atomic?: true,
  bulk_actions_default_to_errors?: true,
  policies: [no_filter_static_forbidden_reads?: false]

config :phoenix, :json_library, Jason

if config_env() == :test, do: import_config("test.exs")
