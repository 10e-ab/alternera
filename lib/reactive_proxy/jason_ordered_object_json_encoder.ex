# JSON.Encoder for Jason.OrderedObject, in its key order: the code that keeps
# a JSON body's key order decodes it with Jason (`objects: :ordered_objects`),
# and those objects reach Phoenix responses (the health report) and jsonb
# columns (a step's saved output), which encode with Elixir's JSON
# (config.exs). Jason ships only a Jason.Encoder for it.
defimpl JSON.Encoder, for: Jason.OrderedObject do
  def encode(%{values: values}, encoder), do: :json.encode_key_value_list(values, encoder)
end
