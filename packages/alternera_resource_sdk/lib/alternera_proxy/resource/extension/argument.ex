defmodule AlterneraProxy.Resource.Extension.Argument do
  @moduledoc """
  `argument :name, type` inside an `action` with a `handler`: an input the
  host asks for in the action's dialog. An action that runs an Ash action
  takes that action's own arguments and accepted attributes instead.
  """
  defstruct [
    :name,
    :type,
    :label,
    :description,
    :default,
    constraints: [],
    allow_nil?: true,
    __spark_metadata__: nil
  ]

  @type t :: %__MODULE__{
          name: atom(),
          type: atom() | module(),
          constraints: keyword(),
          label: String.t() | nil,
          description: String.t() | nil,
          default: term(),
          allow_nil?: boolean()
        }
end
