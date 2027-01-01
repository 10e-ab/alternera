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
  alias Alternera.Proxy.RecordingTasks

  @away %DBConnection.ConnectionError{message: "tcp connect: connection refused"}

  setup do
    # No buffer's flush may set or clear the flag under these tests.
    Alternera.RecordingBuffers.suspend()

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

  test "holding the buffers waits for a writer that has none" do
    test = self()

    {:ok, _pid} =
      RecordingTasks.start(fn ->
        Process.sleep(100)
        RecordingOutage.database_up()
        send(test, :written)
      end)

    Alternera.RecordingBuffers.suspend()
    assert_received :written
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

  test "a tenant's counts are announced on its own topic while it sheds, and cleared after" do
    a = "tenant-a-#{System.unique_integer([:positive])}"
    b = "tenant-b-#{System.unique_integer([:positive])}"
    node = node()
    # Counts left without an outage are nobody's.
    RecordingOutage.count_shed(a, :exchanges)
    assert RecordingOutage.shed_counts(a) == %{}
    assert RecordingOutage.announce_shed([]) == []

    RecordingOutage.subscribe(a)
    RecordingOutage.database_down(@away)
    RecordingOutage.count_shed(a, :refused)
    RecordingOutage.count_shed(b, :messages)
    assert RecordingOutage.shed_counts(a) == %{exchanges: 1, refused: 1}

    announced = RecordingOutage.announce_shed([])
    assert Enum.sort(announced) == [a, b]
    assert_receive {:recording_shed, ^a, ^node, %{exchanges: 1, refused: 1}}
    # Said again unchanged, so that a subscriber knows the node is alive.
    assert announced |> RecordingOutage.announce_shed() |> Enum.sort() == [a, b]
    assert_receive {:recording_shed, ^a, ^node, %{exchanges: 1, refused: 1}}

    :ets.delete_all_objects(:recording_outage_shed)
    RecordingOutage.database_up()
    assert RecordingOutage.announce_shed(announced) == []
    assert_receive {:recording_shed, ^a, ^node, cleared} when cleared == %{}
    refute_received {:recording_shed, ^b, _node, _counts}
  end

  test "the summary words every kind" do
    assert RecordingOutage.shed_summary(%{}) == nil

    assert RecordingOutage.shed_summary(%{exchanges: 1}) ==
             "1 exchange has gone unrecorded so far"

    assert RecordingOutage.shed_summary(%{refused: 12}) == "12 requests have been refused so far"

    assert RecordingOutage.shed_summary(%{
             exchanges: 1_234_567,
             connections: 312,
             messages: 2,
             refused: 1
           }) ==
             "1,234,567 exchanges, 312 connections and 2 WebSocket messages have gone " <>
               "unrecorded, and 1 request has been refused so far"
  end

  test "nothing shed, nothing notified" do
    RecordingOutage.database_down(@away)
    RecordingOutage.database_up()
    assert SystemNotifications.fetch("recording_outage", []) == nil
  end
end
