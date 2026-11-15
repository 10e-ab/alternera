defimpl Enumerable, for: AlterneraProxy.Plugin.Provisional.JsonSchema.AnyFormat do
  # `AnyFormat.supported_formats/0`: every format is a member, and nothing
  # is listed.
  def member?(_formats, _format), do: {:ok, true}
  def count(_formats), do: {:error, __MODULE__}
  def slice(_formats), do: {:error, __MODULE__}
  def reduce(_formats, {:cont, acc}, _fun), do: {:done, acc}
  def reduce(_formats, {:halt, acc}, _fun), do: {:halted, acc}
  def reduce(formats, {:suspend, acc}, fun), do: {:suspended, acc, &reduce(formats, &1, fun)}
end
