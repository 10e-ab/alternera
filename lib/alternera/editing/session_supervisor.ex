defmodule Alternera.Editing.SessionSupervisor do
  @moduledoc """
  Starts the editing sessions (`Editing.Session`), one per open document,
  each registered in `Alternera.Editing.SessionRegistry` under its key,
  and the review sessions (`Review.Session`), which share its cap.

  Both are `:temporary`: a session that crashed is not restarted. A
  restart would recover nothing, since every applied operation is already
  in the draft row and a restarted session starts with no participants, and it
  was dangerous: one whose `init` failed again (the database down, its
  document deleted, a draft row it cannot load) was retried at once, every
  try counting against this supervisor's restart intensity, which then
  shut down every other user's session on the node. A temporary child's
  exit never counts, so a crash ends only its own session. Its participants
  monitor it and join again (`Editing.SessionWatch`; `Editing.Sessions.open/2`
  starts a fresh one from the draft row), unless the key keeps crashing
  (`Editing.SessionCrashes`).
  """

  use DynamicSupervisor

  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one, max_children: 200)
end
