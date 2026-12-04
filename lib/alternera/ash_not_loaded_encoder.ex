# Jason.Encoder for Ash.NotLoaded so AshJsonApi responses serialize gracefully
# when some fields are not loaded. The returned iodata is spliced verbatim into
# the JSON output, so "null" encodes as JSON null (not the string "null").
defimpl Jason.Encoder, for: Ash.NotLoaded do
  def encode(_value, _opts), do: "null"
end
