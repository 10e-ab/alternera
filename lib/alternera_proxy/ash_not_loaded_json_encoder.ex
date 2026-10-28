# JSON.Encoder for Ash.NotLoaded, the twin of the Jason one in
# ash_not_loaded_encoder.ex: Phoenix and the jsonb columns encode with
# Elixir's JSON (config.exs), which does not consult Jason.Encoder. A field
# that was not loaded encodes as JSON null.
defimpl JSON.Encoder, for: Ash.NotLoaded do
  def encode(_value, _encoder), do: "null"
end
