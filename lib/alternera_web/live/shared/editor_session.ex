defmodule AlterneraWeb.Live.Shared.EditorSession do
  @moduledoc """
  Leaving an editor's editing session.

  An editor component joins an editing session
  (`Alternera.Editing.Session`) when it mounts. A live component has no
  unmount callback, and the session drops a participant only when it leaves
  or its process (the LiveView) dies, so once the editor is no longer shown
  its participant would stay joined: its presence chip lingers in that draft
  and the session never idles. The editor tells its host which session it
  joined (`{:editor_session, editor_id, pid, participant_id}`, sent by the
  editor under its own message name); the host keeps it and leaves it here.
  """

  require Logger

  alias Alternera.Editing.Session

  @doc """
  Leaves a session its host keeps. One that is gone (it stopped, or the call
  timed out) has nothing to leave; that is logged and the host goes on.
  """
  @spec leave(%{editor_id: term(), pid: pid(), participant_id: String.t()}) :: :ok
  def leave(%{pid: pid, participant_id: participant_id, editor_id: editor_id}) do
    Session.leave(pid, participant_id)
  catch
    :exit, reason ->
      Logger.warning(
        "Could not leave the editing session of editor #{inspect(editor_id)}: #{inspect(reason)}"
      )

      :ok
  end
end
