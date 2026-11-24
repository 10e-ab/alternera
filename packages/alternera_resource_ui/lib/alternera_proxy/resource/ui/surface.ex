defmodule AlterneraProxy.Resource.UI.Surface do
  @moduledoc """
  The optional callbacks of a surface (`use AlterneraProxy.Resource.UI,
  :surface`), for one offered as a Workbench item: the Workbench calls them
  as it calls its own item types.

    * `load/2` runs when the tab opens and when a reload restores it, with
      the `arg` the tab was opened on; what it returns is the component's
      `state` assign until the tab closes. Without it `state` is nil.
    * `title/1` names the tab from that state; without it the tab takes
      the declaration's label.
    * `request_close/1`: the tab asks before it closes; `{:ask, question}`
      keeps it open with the question shown (unsaved work).
  """

  alias AlterneraProxy.Resource.UI.Context

  @callback load(arg :: String.t() | nil, Context.t()) :: {:ok, term()} | {:error, String.t()}
  @callback title(state :: term()) :: String.t()
  @callback request_close(state :: term()) :: :close | {:ask, String.t()}

  @optional_callbacks load: 2, title: 1, request_close: 1
end
