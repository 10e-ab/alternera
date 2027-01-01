defmodule AlterneraWeb.ProxyMonitor.HttpTabRecordingOutageTest do
  @moduledoc """
  The HTTP tab's warning while the recording database is away and the
  viewer's tenant sheds: its own counts, summed over the nodes, live, and
  gone when the database returns.
  """
  # async: false — the outage flag and the shed table are the node's.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Proxy.RecordingOutage
  alias AlterneraWeb.ProxyMonitor.Shared.RecordingShed

  @moduletag capture_log: true

  @away %DBConnection.ConnectionError{message: "tcp connect: connection refused"}
  # Past the sampler's tick, once a second.
  @tick [timeout: 5_000]
  @title "Recording database unreachable"

  setup %{conn: conn} do
    # No buffer's flush may set or clear the flag under these tests.
    Alternera.RecordingBuffers.suspend()
    reset()
    on_exit(&reset/0)

    tenant = create_tenant()
    other = create_tenant()

    {:ok, conn: conn, tenant: tenant, other: other}
  end

  defp reset do
    :ets.delete_all_objects(:recording_outage_shed)
    RecordingOutage.database_up()
  end

  defp open(conn, tenant, path \\ "/monitor?monitor_tab=http") do
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    {:ok, view, _html} = live(log_in_user(conn, user), path)
    render_async(view, 5_000)
    view
  end

  defp warning?(view, text \\ @title), do: has_element?(view, "#http-tab", text)

  test "the tenant that sheds sees its counts live, another tenant does not", ctx do
    view = open(ctx.conn, ctx.tenant)
    other_view = open(ctx.conn, ctx.other)
    refute warning?(view)

    RecordingOutage.database_down(@away)
    for _ <- 1..2, do: RecordingOutage.count_shed(ctx.tenant.id, :exchanges)
    RecordingOutage.count_shed(ctx.tenant.id, :connections)

    assert_eventually(
      fn ->
        assert warning?(view, "2 exchanges and 1 connection have gone unrecorded so far")
      end,
      @tick
    )

    assert warning?(view)

    RecordingOutage.count_shed(ctx.tenant.id, :refused)
    assert_eventually(fn -> assert warning?(view, "1 request has been refused so far") end, @tick)
    refute warning?(other_view)

    RecordingOutage.database_up()
    assert_eventually(fn -> refute warning?(view) end, @tick)
  end

  test "a page opened paused during the outage shows it", ctx do
    RecordingOutage.database_down(@away)
    RecordingOutage.count_shed(ctx.tenant.id, :exchanges)

    paused_at = System.system_time(:millisecond)
    view = open(ctx.conn, ctx.tenant, "/monitor?monitor_tab=http&paused_at=#{paused_at}")
    assert warning?(view, "1 exchange has gone unrecorded so far")
  end

  test "the nodes' counts are summed, and another tenant's message is dropped", ctx do
    view = open(ctx.conn, ctx.tenant)

    send(view.pid, {:recording_shed, ctx.other.id, :a@host, %{exchanges: 5}})
    refute warning?(view)

    send(view.pid, {:recording_shed, ctx.tenant.id, :a@host, %{exchanges: 1_200}})
    send(view.pid, {:recording_shed, ctx.tenant.id, :b@host, %{exchanges: 4}})
    render(view)
    assert warning?(view, "1,204 exchanges have gone unrecorded so far")

    send(view.pid, {:recording_shed, ctx.tenant.id, :a@host, %{}})
    render(view)
    assert warning?(view, "4 exchanges have gone unrecorded so far")
  end

  test "a tenant switch on the open page drops the old tenant's counts and its topic", ctx do
    user = create_user(%{current_tenant_id: ctx.tenant.id, timezone: "UTC"})
    create_membership(user, ctx.other)
    {:ok, view, _html} = live(log_in_user(ctx.conn, user), "/monitor?monitor_tab=http")
    render_async(view, 5_000)

    RecordingOutage.database_down(@away)
    RecordingOutage.count_shed(ctx.tenant.id, :exchanges)
    assert_eventually(fn -> assert warning?(view) end, @tick)

    render_patch(view, "/monitor?monitor_tab=http&tenant_id=#{ctx.other.id}")
    render_async(view, 5_000)
    refute warning?(view)

    RecordingOutage.count_shed(ctx.other.id, :messages)

    assert_eventually(
      fn ->
        assert warning?(view, "1 WebSocket message has gone unrecorded so far")
      end,
      @tick
    )
  end

  test "a node not heard from drops out" do
    shed = RecordingShed.put(%{}, :a@host, %{exchanges: 3}, 0)
    shed = RecordingShed.put(shed, :b@host, %{exchanges: 1}, 5_000)
    stale = RecordingShed.stale_ms()

    assert RecordingShed.summary(shed, stale - 1) =~ "4 exchanges"
    assert RecordingShed.summary(shed, stale) =~ "1 exchange has"
    assert RecordingShed.summary(shed, stale + 5_000) == nil
  end
end
