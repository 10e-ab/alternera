defmodule AlterneraProxy.Resource.Extension.Field do
  @moduledoc """
  `field :attribute, Module` in `alternera_resource`'s `ui`: a function
  component drawn as one attribute's control in the record form and an
  action's dialog, in place of the one the form picks by type
  (`AlterneraProxy.Resource.UI`, kind B).
  """
  defstruct [:attribute, :module, :__spark_metadata__]

  @type t :: %__MODULE__{attribute: atom(), module: module()}
end
