defmodule AlterneraWeb.Plugs.DevServerChecks do
  @moduledoc """
  The checks a development server makes before every request: recompile what
  changed (`Phoenix.CodeReloader`), look for pending Ash migrations
  (`AshPhoenix.Plug.CheckCodegenStatus`) and for unapplied ones
  (`Phoenix.Ecto.CheckRepoStatus`). The endpoint plugs this module only when
  `code_reloader` is on.

  Together they take about 200 ms when nothing changed, and the code reloader
  takes one request at a time. The system tests make up to several hundred
  API calls per file, so their requests name themselves in the `user-agent`
  (`system_test_agent/0`) and skip the checks. Their bootstrap makes one call
  without that name first, so each test file still runs against the code as it
  is on disk when the file starts.
  """

  @behaviour Plug

  import Plug.Conn, only: [get_req_header: 2]

  alias AshPhoenix.Plug.CheckCodegenStatus
  alias Phoenix.Ecto.CheckRepoStatus

  @system_test_agent "alternera-system-test"

  @doc "The `user-agent` of an API call made by the system tests."
  def system_test_agent, do: @system_test_agent

  @impl true
  def init(opts) do
    [
      {Phoenix.CodeReloader, Phoenix.CodeReloader.init([])},
      {CheckCodegenStatus, CheckCodegenStatus.init([])},
      {CheckRepoStatus, CheckRepoStatus.init(opts)}
    ]
  end

  @impl true
  def call(conn, checks) do
    if get_req_header(conn, "user-agent") == [@system_test_agent],
      do: conn,
      else: run(checks, conn)
  end

  defp run([], conn), do: conn
  defp run(_checks, %{halted: true} = conn), do: conn
  defp run([{plug, opts} | rest], conn), do: run(rest, plug.call(conn, opts))
end
