defmodule AlterneraProxy.Resource.Extension.View do
  @moduledoc """
  `view :id, "Label", Module` in `alternera_resource`'s `ui`: a LiveComponent
  offered beside Table and Tree, fed the records the search matches
  (`AlterneraProxy.Resource.UI`, kind F).
  """
  defstruct [
    :id,
    :label,
    :module,
    :icon,
    :description,
    limit: 500,
    reads_own: false,
    __spark_metadata__: nil,
    __identifier__: nil
  ]

  @type t :: %__MODULE__{
          id: atom(),
          label: String.t(),
          module: module(),
          icon: String.t() | nil,
          description: String.t(),
          limit: pos_integer(),
          reads_own: boolean()
        }
end
