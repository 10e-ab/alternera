defmodule AlterneraProxy.Monitoring.InstanceRegistryTest do
  @moduledoc """
  Verifies the heartbeat upsert semantics that the orphan sweeper relies on:
  a repeat heartbeat updates `last_heartbeat_at` (and `node_name`) but PRESERVES
  the original `started_at`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Monitoring.InstanceRegistry

  defp system, do: AlterneraProxy.SystemActor.new()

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
end
