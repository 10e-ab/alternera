defmodule Alternera.SandboxedEndpoint do
  @moduledoc """
  `AlterneraWeb.Endpoint` served on a port of the test's own, for an async
  test whose code calls the proxy over HTTP (the assistant's MCP calls).

  Each request takes the test's `$callers` chain before the endpoint runs
  (`Alternera.ScopedEnv.adopt_callers/1`), so it reads through the test's
  SQL sandbox connection and sees the test's `ScopedEnv`, licensing and
  settings overrides, and the entries that point a process at the test's
  own settings cache and pipelines engine (`DataCase`'s test instances),
  as `Assistant.Conversations` hands them to a conversation's server: the
  listener is the test's alone, so whoever calls it works for that test.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that checks nothing.
  use Boundary, top_level?: true, check: [in: false, out: false]

  @behaviour Plug

  alias Alternera.Pipelines.Engine
  alias Alternera.ScopedEnv
  alias Alternera.SettingsCache

  @doc """
  Serves the endpoint for the calling test on a loopback port under its
  test supervisor; returns the port.
  """
  @spec start() :: :inet.port_number()
  def start do
    {:ok, listener} =
      ExUnit.Callbacks.start_supervised(
        {Bandit,
         plug: {__MODULE__, {self(), instance_entries()}},
         port: 0,
         ip: :loopback,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    port
  end

  defp instance_entries,
    do: SettingsCache.instance_pdict_entries() ++ Engine.instance_pdict_entries()

  @impl Plug
  def init({owner, entries}) when is_pid(owner), do: {owner, entries}

  @impl Plug
  def call(conn, {owner, entries}) do
    ScopedEnv.adopt_callers(ScopedEnv.callers_of(owner))
    Enum.each(entries, fn {key, value} -> Process.put(key, value) end)
    AlterneraWeb.Endpoint.call(conn, AlterneraWeb.Endpoint.init([]))
  end
end
