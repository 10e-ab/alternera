defimpl Ymlr.Encoder, for: AlterneraProxy.ExportImport.OrderedMap do
  # Ymlr's map encoder writes the pairs in the order they enumerate.
  def encode(ordered, indent_level, opts), do: Ymlr.Encode.map(ordered, indent_level, opts)
end
