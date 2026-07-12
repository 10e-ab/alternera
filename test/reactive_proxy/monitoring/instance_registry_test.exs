defmodule ReactiveProxy.Monitoring.InstanceRegistryTest do
  @moduledoc """
  Verifies the heartbeat upsert semantics that the orphan sweeper relies on:
  a repeat heartbeat updates `last_heartbeat_at` (and `node_name`) but PRESERVES
  the original `started_at`, and the `:dead` read action selects instances by
  staleness.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Monitoring.InstanceRegistry

  defp system, do: ReactiveProxy.SystemActor.new()

  test "heartbeat upsert preserves started_at but refreshes last_heartbeat_at" do
    instance_id = "inst-#{System.unique_integer([:positive])}"
    boot = DateTime.add(DateTime.utc_now(), -600, :second)

    {:ok, first} =
      InstanceRegistry.heartbeat(
        %{
          instance_id: instance_id,
          node_name: "a@127.0.0.1",
          started_at: boot,
          last_heartbeat_at: boot
        },
        actor: system()
      )

    later = DateTime.utc_now()

    {:ok, second} =
      InstanceRegistry.heartbeat(
        %{
          instance_id: instance_id,
          node_name: "a@127.0.0.1",
          # A returning heartbeat carries a NEW started_at, which must be ignored
          # on upsert so the original boot time survives.
          started_at: later,
          last_heartbeat_at: later
        },
        actor: system()
      )

    assert second.id == first.id, "upsert must update the same row, not insert a new one"
    assert DateTime.compare(second.started_at, boot) == :eq, "started_at must be preserved"
    assert DateTime.compare(second.last_heartbeat_at, later) == :eq, "heartbeat must advance"
  end

  test ":dead selects instances whose heartbeat is older than the cutoff" do
    stale_id = "stale-#{System.unique_integer([:positive])}"
    fresh_id = "fresh-#{System.unique_integer([:positive])}"

    old = DateTime.add(DateTime.utc_now(), -300, :second)
    now = DateTime.utc_now()

    {:ok, _} =
      InstanceRegistry.heartbeat(
        %{instance_id: stale_id, node_name: "n", started_at: old, last_heartbeat_at: old},
        actor: system()
      )

    {:ok, _} =
      InstanceRegistry.heartbeat(
        %{instance_id: fresh_id, node_name: "n", started_at: now, last_heartbeat_at: now},
        actor: system()
      )

    cutoff = DateTime.add(DateTime.utc_now(), -60, :second)
    {:ok, dead} = InstanceRegistry.dead(cutoff, actor: system())
    dead_ids = Enum.map(dead, & &1.instance_id)

    assert stale_id in dead_ids
    refute fresh_id in dead_ids
  end
end
