# The Postgrex types every repo connects with (`types:` in config.exs): the
# defaults, with Elixir's built-in `JSON` encoding and decoding the json and
# jsonb columns instead of Jason. `config :postgrex, :json_library` would do
# the same only after a rebuild of the postgrex dependency, which compiles
# `Postgrex.DefaultTypes` with the setting it finds then.
#
# Measured on recorded rows (2026-10-15): `JSON` spends 35% fewer reductions
# than Jason on an `http_exchanges` row's jsonb columns and half the time on
# a pipeline execution's summary. A struct headed for a jsonb column needs a
# `JSON.Encoder` implementation; a `Jason.Encoder` one is not consulted.
Postgrex.Types.define(
  AlterneraProxy.PostgrexTypes,
  Ecto.Adapters.Postgres.extensions(),
  json: JSON
)
