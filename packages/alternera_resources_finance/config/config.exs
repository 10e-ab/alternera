import Config

config :ash,
  default_string_length_count: :codepoints,
  default_actions_require_atomic?: true,
  bulk_actions_default_to_errors?: true,
  policies: [no_filter_static_forbidden_reads?: false]

config :alternera_resources_finance,
  ecto_repos: [AlterneraProxy.Resource.Repo],
  ash_domains: [AlterneraProxy.Resources.Finance]

# Codegen is told where to write with flags, not a `priv` here: Ecto resolves
# a repo's `priv` against the SDK's app dir, so it would land in the SDK:
#
#     mix ash.codegen NAME --migration-path priv/resource_repo/migrations \
#       --snapshot-path priv/resource_snapshots

if config_env() == :test, do: import_config("test.exs")
