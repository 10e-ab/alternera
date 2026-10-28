defimpl Enumerable, for: AlterneraProxy.ExportImport.OrderedMap do
  # An `OrderedMap` enumerates as its key-value pairs, in their order.
  def count(%{pairs: pairs}), do: {:ok, length(pairs)}
  def member?(%{pairs: pairs}, element), do: {:ok, element in pairs}
  def slice(_ordered), do: {:error, __MODULE__}
  def reduce(%{pairs: pairs}, acc, fun), do: Enumerable.List.reduce(pairs, acc, fun)
end
