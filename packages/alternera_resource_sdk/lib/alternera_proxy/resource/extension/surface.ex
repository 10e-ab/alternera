defmodule AlterneraProxy.Resource.Extension.Surface do
  @moduledoc """
  A LiveComponent the host mounts in a place of its own
  (`AlterneraProxy.Resource.UI`, kinds H and I): `page :id, "Label", Module`
  in a domain's `alternera_ui`, at `/resources/<package id>/pages/<id>`, and
  `workbench_item :id, "Label", Module` in a resource's `ui` or a domain's
  `alternera_ui`, as a Workbench tab. `kind` says which.
  """
  defstruct [
    :id,
    :label,
    :module,
    :description,
    kind: :page,
    __spark_metadata__: nil,
    __identifier__: nil
  ]

  @type t :: %__MODULE__{
          id: atom(),
          label: String.t(),
          module: module(),
          description: String.t(),
          kind: :page | :workbench_item
        }
end
