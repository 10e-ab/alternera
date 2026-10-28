defmodule AlterneraProxy.Editing.SessionSupervisor do
  @moduledoc """
  Starts the editing sessions (`Editing.Session`), one per open document,
  each registered in `AlterneraProxy.Editing.SessionRegistry` under its key.
  A session is `:transient`: one that stops after its last client left is
  not restarted, one that crashed is, and resumes from its draft row.
  """

  use DynamicSupervisor

  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one, max_children: 200)
end
