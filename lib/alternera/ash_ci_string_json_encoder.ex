# JSON.Encoder for Ash.CiString (a user's email is one): Ash ships only a
# Jason.Encoder, and Phoenix and the jsonb columns encode with Elixir's JSON
# (config.exs). Encodes as the string it holds, as Ash's Jason one does.
defimpl JSON.Encoder, for: Ash.CiString do
  def encode(ci_string, encoder), do: encoder.(Ash.CiString.value(ci_string), encoder)
end
