defmodule Alternera.Proxy.RecordingOutageTest do
  @moduledoc """
  The outage flag the recording buffers set and clear through
  `RecordingRetry.insert_classified/3`, and the shed counts it keeps for
  the tenants whose policy is not to hold: counted per tenant and kind
  while the database is away, logged, notified and reset when it returns.
  """
  # async: false — the flag and the shed table are the node's.
  use Alternera.DataCase, async: false

  import ExUnit.CaptureLog

  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingRetry

  @away %DBConnection.ConnectionError{message: "tcp connect: connection refused"}

  # Every recording buffer reports to the node's flag: a flush that lands
  # calls `database_up/0`. Rows an earlier test left buffered flushed in
  # the middle of these tests and cleared the outage they had just set.
  # Suspended between callbacks, a buffer has no flush in flight.
  @buffers [
    Alternera.Proxy.ExchangeBuffer,
    Alternera.Proxy.WebsocketMessageBuffer,
    Alternera.Proxy.WebsocketSessionBuffer,
    Alternera.Pipelines.ExecutionBuffer,
    Alternera.Testing.TestExecutionBuffer
  ]

  setup do
    suspended = for name <- @buffers, pid = Process.whereis(name), do: pid
    Enum.each(suspended, &:sys.suspend/1)
    on_exit(fn -> Enum.each(suspended, &resume/1) end)

    RecordingOutage.database_up()
    :ets.delete_all_objects(:recording_outage_shed)

    on_exit(fn ->
      RecordingOutage.database_up()
      :ets.delete_all_objects(:recording_outage_shed)
    end)

    :ok
  end

  test "a known-transient insert failure marks the database down, a landed insert up" do
    refute RecordingOutage.down?()
    assert RecordingOutage.since() == nil

    assert RecordingOutage.database_down(@away) == :down
    assert RecordingOutage.down?()
    assert is_integer(RecordingOutage.since())
    assert RecordingOutage.database_down(@away) == :already_down

    # Every failed flush through the outage reports it; the start stays.
    since = RecordingOutage.since()
    Process.sleep(5)
    assert RecordingOutage.database_down(@away) == :already_down
    assert RecordingOutage.since() == since

    # The duration is the monotonic time since the start, whatever the
    # clock's sign (negative on a fresh node).
    test = self()
    handler = "recording-outage-up-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :recording_outage, :up],
      fn _event, measurements, _metadata, _config -> send(test, {:up, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert RecordingOutage.database_up() == :up
    assert_receive {:up, %{duration_ms: duration_ms}}
    assert duration_ms >= 5 and duration_ms < 5_000
    refute RecordingOutage.down?()
    assert RecordingOutage.database_up() == :already_up
  end

  test "the shared insert flips the flag", %{} do
    # A failing insert: the repo is the sandboxed one, the table does not
    # exist, which is a poison failure and not an outage.
    assert {:error, :poison, _e} =
             RecordingRetry.insert_classified("no_such_table", [%{id: 1}], repo: Alternera.Repo)

    refute RecordingOutage.down?()

    RecordingOutage.database_down(@away)

    assert {:ok, 0} =
             RecordingRetry.insert_classified("http_exchanges", [], repo: Alternera.Repo)

    refute RecordingOutage.down?()
  end

  test "shed rows are counted per tenant and kind, logged once, and reset when the database returns" do
    a = Alternera.TestHelpers.create_tenant()
    b = Alternera.TestHelpers.create_tenant()
    RecordingOutage.database_down(@away)
    # The test log level is `:none`: let this module's warnings through.
    Logger.put_module_level(RecordingOutage, :warning)
    on_exit(fn -> Logger.delete_module_level(RecordingOutage) end)

    log =
      capture_log([level: :warning], fn ->
        assert RecordingOutage.count_shed(a.id, :exchanges) == 1
        assert RecordingOutage.count_shed(a.id, :exchanges) == 2
        assert RecordingOutage.count_shed(a.id, :refused) == 1
        assert RecordingOutage.count_shed(b.id, :messages) == 1
      end)

    assert log =~ "tenant #{a.id} does not hold traffic"
    assert length(String.split(log, "tenant #{a.id} does not hold")) == 3

    assert RecordingOutage.shed_counts() == %{
             {a.id, :exchanges} => 2,
             {a.id, :refused} => 1,
             {b.id, :messages} => 1
           }

    log = capture_log([level: :warning], fn -> assert RecordingOutage.database_up() == :up end)
    assert log =~ "tenant #{a.id}: 2 exchanges unrecorded, 1 request refused"
    assert log =~ "tenant #{b.id}: 1 WebSocket message unrecorded"
    assert RecordingOutage.shed_counts() == %{}
  end

  test "the database's return raises a notification for the installation and the tenant" do
    tenant = Alternera.TestHelpers.create_tenant()
    RecordingOutage.database_down(@away)
    RecordingOutage.count_shed(tenant.id, :exchanges)
    RecordingOutage.database_up()

    assert %{message: message} = SystemNotifications.fetch("recording_outage", [])
    assert message =~ "tenant #{tenant.id}: 1 exchange unrecorded"

    assert %{message: tenant_message} =
             SystemNotifications.fetch("recording_outage:#{tenant.id}", tenant_id: tenant.id)

    assert tenant_message =~ "1 exchange unrecorded"
  end

  test "nothing shed, nothing notified" do
    RecordingOutage.database_down(@away)
    RecordingOutage.database_up()
    assert SystemNotifications.fetch("recording_outage", []) == nil
  end

  # A buffer that stopped meanwhile (its supervisor restarted it) has
  # nothing to resume.
  defp resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end
