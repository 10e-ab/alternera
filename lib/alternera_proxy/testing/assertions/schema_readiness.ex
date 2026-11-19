defmodule AlterneraProxy.Testing.Assertions.SchemaReadiness do
  @moduledoc """
  Whether a `json_schema` assertion's schema can be run as it is: the
  registry schemas it names (`{"$ref": "registry:<name>"}`) are read above
  this boundary, by the caller that knows the tenant
  (`Testing.AssertionSchemas.resolve/3`), and embedded before the
  assertion runs. One that was not read would match anything
  (`Plugin.Provisional.JsonSchema` stands in for it), so the assertion
  fails instead, naming the schema, never a value.
  """

  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @doc """
  The reason `config`'s schema cannot run, or nil: the read error the
  caller left in `"schema_error"`, or a registry name nothing embedded.
  """
  @spec problem(map()) :: String.t() | nil
  def problem(%{"schema_error" => reason}) when is_binary(reason), do: reason

  def problem(%{"schema" => schema}) when is_map(schema) do
    case JsonSchema.unresolved_references(schema) do
      [] -> nil
      names -> "it names #{Enum.map_join(names, ", ", &"registry:#{&1}")}, which was not read"
    end
  end

  def problem(_config), do: nil
end
