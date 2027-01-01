defmodule Alternera.OutageHelpers do
  @moduledoc """
  A database that the health check finds away while the test's own connection
  goes on: what is answered without it shows as no query made.

  Everything here is global to the node (the offline mode's snapshot, the
  vault's key, the health check and the copy), so a module that uses it is
  `async: false`.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  import Alternera.SpoolHelpers, only: [key: 0, replace_spool: 0]
  import Alternera.TestHelpers
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Alternera.DatabaseOfflineMode
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.RecordingAndCleanupSupervisor
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SignInCopy.Pending
  alias Alternera.Vault

  @on %{enabled: true, spool_max_bytes: 1_073_741_824}
  @gone {:error, %RuntimeError{message: "connection refused"}}
  @there {:ok, %{rows: [[false]]}}

  @doc "A health check that asks an agent in place of the database: give it on as `answers`."
  def start_health_check do
    vault = Application.get_env(:alternera, Vault)

    Application.put_env(:alternera, Vault,
      ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "T", key: key(), iv_length: 12}]
    )

    Alternera.RecordingBuffers.suspend()
    # Another test, or a slow insert of one, may have left it set.
    RecordingOutage.database_up()
    :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, DatabaseHealth)
    replace_spool()
    answers = start_supervised!({Agent, fn -> @there end})
    ask = fn _sql, _params -> Agent.get(answers, & &1) end
    start_supervised!({DatabaseHealth, interval: 5, connect: fn -> {:ok, ask} end, pool: ask})

    on_exit(fn ->
      Pending.forget_all()
      Declaration.withdraw("the test")
      DatabaseOfflineMode.clear()
      # The loader hears of it from the topic; the next test must not find rows.
      DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
      Loader.settle()
      Application.put_env(:alternera, Vault, vault)
      {:ok, _pid} = Supervisor.restart_child(RecordingAndCleanupSupervisor, DatabaseHealth)
      RecordingOutage.database_up()
    end)

    answers
  end

  def turn_on do
    DatabaseOfflineMode.put(@on)
    assert_eventually(fn -> assert SignInCopy.loaded?() and DatabaseHealth.active?() end)
  end

  @doc "From the first check without an answer the copy answers."
  def go_away(%{answers: answers}) do
    Loader.settle()
    Agent.update(answers, fn _ -> @gone end)
    assert_eventually(fn -> assert SignInCopy.answers?() end, timeout: 3_000)
  end

  def go_offline(ctx) do
    go_away(ctx)
    assert_eventually(fn -> assert DatabaseHealth.offline?() end, timeout: 3_000)
  end

  @doc "The database answers and takes no changes, as a standby does."
  def make_read_only(%{answers: answers}) do
    Loader.settle()
    Agent.update(answers, fn _ -> {:ok, %{rows: [[true]]}} end)
    assert_eventually(fn -> assert DatabaseHealth.cannot_save?() end, timeout: 3_000)
  end

  def come_back(%{answers: answers}) do
    Agent.update(answers, fn _ -> @there end)
    assert_eventually(fn -> assert DatabaseHealth.readable?() end, timeout: 3_000)
  end
end
