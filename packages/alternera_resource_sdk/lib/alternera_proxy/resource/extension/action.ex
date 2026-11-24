defmodule AlterneraProxy.Resource.Extension.Action do
  @moduledoc """
  `action :id, "Label"` in `alternera_resource`'s `ui`: something a user does
  to the resource, a record or a selection of records, drawn by the host
  wherever it fits (`AlterneraProxy.Resource.UI`, kind E). `run` names an
  Ash action of the resource; `handler` a module with `handle_action/4`
  for work that is not one Ash action.
  """
  defstruct [
    :id,
    :label,
    :run,
    :handler,
    :icon,
    :confirm,
    :description,
    :visible,
    on: :record,
    read_only: false,
    arguments: [],
    __spark_metadata__: nil,
    __identifier__: nil
  ]

  @type on :: :resource | :record | :selection

  @type t :: %__MODULE__{
          id: atom(),
          label: String.t(),
          on: on(),
          run: atom() | nil,
          handler: module() | nil,
          icon: String.t() | nil,
          confirm: String.t() | nil,
          description: String.t(),
          read_only: boolean(),
          visible: {module(), atom()} | nil,
          arguments: [AlterneraProxy.Resource.Extension.Argument.t()]
        }
end
