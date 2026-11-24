defmodule AlterneraProxy.Resource.Extension.Panel do
  @moduledoc """
  `panel :id, "Label", Module` in `alternera_resource`'s `ui`: a LiveComponent
  shown as a tab of an opened record beside its history
  (`AlterneraProxy.Resource.UI`, kind D).
  """
  defstruct [:id, :label, :module, :description, :__spark_metadata__, :__identifier__]

  @type t :: %__MODULE__{id: atom(), label: String.t(), module: module(), description: String.t()}
end
