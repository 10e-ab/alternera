defmodule Alternera.Proxy.DatabaseHealth.DeclarationTest do
  # async: false — the offline mode, the vault's key, the health check and the
  # declaration are global to the node.
  use Alternera.DataCase, async: false

  import Alternera.OutageHelpers
  import Alternera.TestHelpers, only: [assert_eventually: 2, create_tenant: 0]

  alias Alternera.Accounts.Tenant
  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.ClientLimits.Flusher
  alias Alternera.Proxy.ClientLimits.Quota
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.DatabaseHealth.JobPause
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    %{answers: start_health_check()}
  end

  test "quota counts are kept, not saved in a database that may be on its way elsewhere" do
    turn_on()
    tenant = create_tenant()
    table = :ets.new(:declared_quota, [:public, :set])

    flusher =
      start_supervised!(
        {Flusher, name: :declared_quota, table: table, own_table: false, tick: false}
      )

    Sandbox.allow(Repo, self(), flusher)
    key = {tenant.id, "forward", "client:u"}
    {:ok, _} = Quota.count(table, key, %{requests: 10, period: :day}, DateTime.utc_now())

    :ok = Declaration.declare("Kim")
    :ok = Flusher.flush(:declared_quota)
    assert [{_, 1, 0}] = Quota.rows(table)

    :ok = Declaration.withdraw("Kim")
    assert_eventually(fn -> assert DatabaseHealth.readable?() end, timeout: 3_000)
    :ok = Flusher.flush(:declared_quota)
    assert [{_, 0, 1}] = Quota.rows(table)
  end

  test "background jobs wait for its end, but for a queue that was paused already" do
    turn_on()

    queues =
      start_supervised!({Agent, fn -> %{"default" => false, "git" => true} end}, id: :queues)

    set = fn queue, paused? -> Agent.update(queues, &Map.put(&1, queue, paused?)) end
    now = fn -> Agent.get(queues, & &1) end

    start_supervised!(
      {JobPause,
       name: nil,
       queues: fn -> for {queue, paused?} <- now.(), do: %{queue: queue, paused: paused?} end,
       pause: &set.(&1, true),
       resume: &set.(&1, false)}
    )

    :ok = Declaration.declare("Kim")
    assert_eventually(fn -> assert %{"default" => true} = now.() end, timeout: 3_000)

    :ok = Declaration.withdraw("Kim")
    assert_eventually(fn -> assert %{"default" => false} = now.() end, timeout: 3_000)
    assert %{"git" => true} = now.()
  end

  test "it is refused with the mode off" do
    assert {:error, :mode_off} = Declaration.declare("Kim")
    assert Declaration.current() == nil
  end

  test "the database counts as offline until it is ended, whatever it answers", ctx do
    turn_on()
    :ok = DatabaseHealth.subscribe_local()
    assert :ok = Declaration.declare("Kim")

    assert DatabaseHealth.offline?()
    assert DatabaseHealth.hold_writes?()
    assert SignInCopy.answers?()
    # Nothing is saved in a database that may be on its way elsewhere.
    assert_raise DBConnection.ConnectionError, ~r/declared offline/, fn -> Repo.all(Tenant) end

    assert %{
             state: :offline,
             since: since,
             declared: %{by: "Kim", at: since, answers: :all_along}
           } =
             DatabaseHealth.status()

    assert_receive {:database_health, %{declared: %{by: "Kim"}}}

    go_away(ctx)

    assert_eventually(fn -> assert DatabaseHealth.status().declared.answers == :no end,
      timeout: 3_000
    )

    Agent.update(ctx.answers, fn _ -> {:ok, %{rows: [[false]]}} end)

    assert_eventually(
      fn -> assert {:since, %DateTime{}} = DatabaseHealth.status().declared.answers end,
      timeout: 3_000
    )

    assert DatabaseHealth.offline?()
    assert :ok = Declaration.withdraw("Kim")

    assert_eventually(fn -> assert %{state: :online, declared: nil} = DatabaseHealth.status() end,
      timeout: 5_000
    )

    assert DatabaseHealth.readable?()
    assert is_list(Repo.all(Tenant))
  end

  test "a node that starts meanwhile reads the sign-ins before it leaves the database alone",
       ctx do
    turn_on()
    :ok = Declaration.declare("Kim")
    # As after a start: the decision is there, from the file, and no copy is.
    stop_supervised!(DatabaseHealth)
    SignInCopy.clear()
    RecordingOutage.database_up()
    start_check(ctx, 5)

    assert_eventually(fn -> assert DatabaseHealth.active?() end, timeout: 3_000)
    assert DatabaseHealth.readable?()
    assert is_list(Repo.all(Tenant))

    send(Loader, :reload)
    Loader.settle()
    assert SignInCopy.loaded?()

    assert_eventually(
      fn -> assert %{declared: %{by: "Kim"}} = DatabaseHealth.status() end,
      timeout: 3_000
    )

    assert_eventually(fn -> refute DatabaseHealth.readable?() end, timeout: 3_000)
  end

  test "what is told that it ended can use the database" do
    turn_on()
    :ok = Declaration.declare("Kim")
    test_pid = self()
    handler = "declaration-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :database_health, :changed],
      fn _event, _measurements, %{to: to}, _config ->
        refused = :persistent_term.get({Repo, :refused}, nil)
        send(test_pid, {:changed, to, refused, DatabaseHealth.readable?()})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok = Declaration.withdraw("Kim")
    assert_receive {:changed, :online, nil, true}, 3_000
  end

  test "whoever went without one missed check is told when the next is answered", ctx do
    turn_on()
    stop_supervised!(DatabaseHealth)
    start_check(ctx, 60_000)
    :ok = DatabaseHealth.subscribe_local()
    # The first check has been made when its timer is the next one's.
    assert_eventually(
      fn -> assert Process.read_timer(:sys.get_state(DatabaseHealth).timer) > 10_000 end,
      timeout: 3_000
    )

    Agent.update(ctx.answers, fn _ -> {:error, %RuntimeError{message: "gone"}} end)
    send(DatabaseHealth, :check)
    assert_eventually(fn -> refute DatabaseHealth.readable?() end, timeout: 3_000)
    assert DatabaseHealth.status().state == :online

    Agent.update(ctx.answers, fn _ -> {:ok, %{rows: [[false]]}} end)
    flush_health()
    send(DatabaseHealth, :check)
    assert_receive {:database_health, %{state: :online}}, 3_000
    assert DatabaseHealth.readable?()
  end

  test "it is kept in a file, and turning the mode off ends it" do
    turn_on()
    path = SealedTerm.path(InstanceIdentity.id(), "declared")
    :ok = Declaration.declare("Kim")
    assert %{offline?: true, by: "Kim"} = SealedTerm.read(path, "it")
    refute File.read!(path) =~ "Kim"

    DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
    assert_eventually(fn -> assert Declaration.current() == nil end, timeout: 3_000)

    assert_eventually(fn -> assert %{offline?: false} = SealedTerm.read(path, "it") end,
      timeout: 3_000
    )

    assert_eventually(fn -> assert DatabaseHealth.readable?() end, timeout: 3_000)
  end

  test "a restart remembers that it was ended, so an old file elsewhere does not bring it back" do
    turn_on()
    decision = %{offline?: true, by: "Robin", at: DateTime.utc_now()}
    tell(decision)
    :ok = Declaration.withdraw("Kim")

    :persistent_term.erase({Declaration, :decision})
    pid = Process.whereis(Declaration)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}

    assert_eventually(
      fn -> assert Process.whereis(Declaration) not in [nil, pid] end,
      timeout: 3_000
    )

    tell(decision)
    assert Declaration.current() == nil
  end

  test "another node's decision counts when it is the later one" do
    turn_on()
    decision = %{offline?: true, by: "Robin", at: DateTime.utc_now()}
    tell(decision)
    assert %{by: "Robin"} = Declaration.current()
    assert DatabaseHealth.offline?()

    :ok = Declaration.withdraw("Kim")
    tell(decision)
    assert Declaration.current() == nil
    assert DatabaseHealth.readable?()
  end

  defp start_check(ctx, interval) do
    ask = fn _sql, _params -> Agent.get(ctx.answers, & &1) end

    start_supervised!(
      {DatabaseHealth, interval: interval, connect: fn -> {:ok, ask} end, pool: ask}
    )
  end

  defp flush_health do
    receive do
      {:database_health, _status} -> flush_health()
    after
      0 -> :ok
    end
  end

  defp tell(decision) do
    send(Process.whereis(Declaration), {:decided, :other@host, SealedTerm.seal(decision)})
    :sys.get_state(Declaration)
  end
end
