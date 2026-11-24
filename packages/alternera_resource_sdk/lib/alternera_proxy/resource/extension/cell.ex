defmodule AlterneraProxy.Resource.Extension.Cell do
  @moduledoc """
  `cell :field, Module` in `alternera_resource`'s `ui`: a function component
  that draws one attribute's value in the table, the tree and a record's
  details, in place of the plain text (`AlterneraProxy.Resource.UI`, kind A).
  """
  defstruct [:field, :module, :__spark_metadata__]

  @type t :: %__MODULE__{field: atom(), module: module()}
end
