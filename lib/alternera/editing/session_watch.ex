defmodule Alternera.Editing.SessionWatch do
  @moduledoc """
  Tells a client process when the session it is in went down, so it can
  join again at once.

  Sessions (`Editing.Session`, `Review.Session`) are `:temporary`
  (`Editing.SessionSupervisor`): one that crashed is not restarted, and
  its clients hold the pid of a process that is gone. Nothing would tell
  them until their next call failed, and a client that only watches never
  calls. `watch/3` starts a small process under `Alternera.TaskSupervisor`
  that monitors the session and the client; when the session exits with
  any reason but `:normal`, it sends the client

      {tag, id, {:session_down, session_pid, reason}}

  in the envelope the client already routes the session's own messages by
  (`{:editing, key}` for an editor, `{:review, tenant_id}` for a review
  page, `{:editing_observed_down, key}` for an observer), so a host passes
  it on to the component in that session like any other. The client
  ignores one about a pid it no longer holds (it joined a fresh session
  already) and otherwise joins the same key again: `Editing.Sessions`
  starts a new session from the draft row.

  A `:normal` exit is not told: that is an idle stop (no client left) or
  the end of a new document's draft, which the session announced itself
  (`{:committed, _}`, `:discarded`). Nor is a session already gone when
  the watcher starts (`:noproc`, whose reason is unknown): the client
  learns of that on its next call.

  One watcher runs per client process, session and tag
  (`Alternera.Editing.SessionWatchRegistry`): joining the same session
  again starts none. It ends with either process.
  """

  require Logger

  @registry Alternera.Editing.SessionWatchRegistry

  @doc """
  Watches `session` for `client` (default the caller); `envelope` is
  `{tag, id}`.
  """
  @spec watch(pid(), {atom(), term()}, pid()) :: :ok
  def watch(session, {tag, id}, client \\ self())
      when is_pid(session) and is_atom(tag) and is_pid(client) do
    case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
           run(session, client, tag, id)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Session watch of #{inspect(session)} for #{inspect(client)} not started: " <>
            inspect(reason)
        )

        :ok
    end
  end

  # Monitors first, so a watcher found in the registry is watching. A
  # session already gone when it is monitored exits `:noproc`, which says
  # nothing of why: it may have stopped `:normal` (a new document's draft
  # created right after the join), so it is not told. A client holding
  # that pid finds out on its next call, which joins again.
  defp run(session, client, tag, id) do
    session_ref = Process.monitor(session)
    client_ref = Process.monitor(client)

    case Registry.register(@registry, {client, session, tag}, nil) do
      {:ok, _owner} ->
        receive do
          {:DOWN, ^client_ref, :process, _pid, _reason} ->
            :ok

          {:DOWN, ^session_ref, :process, _pid, reason} when reason in [:normal, :noproc] ->
            :ok

          {:DOWN, ^session_ref, :process, _pid, reason} ->
            send(client, {tag, id, {:session_down, session, reason}})
        end

      {:error, {:already_registered, _watcher}} ->
        :ok
    end
  end
end
