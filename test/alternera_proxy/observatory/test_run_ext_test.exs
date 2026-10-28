defmodule AlterneraProxy.Observatory.TestRunExtTest do
  @moduledoc """
  Tests for the 027 `TestRun` extension: target/schedule references,
  `self_update_ran`, and survival of the config target snapshot when the
  target is deleted (nilify).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Observatory.Schedule
  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.Observatory.TestRun

  @actor AlterneraProxy.SystemActor.new()

  defp create_target do
    Target
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "run-target-#{System.unique_integer([:positive])}",
        proxy_host: "10.0.0.9",
        phoenix_host: "10.0.0.9"
      },
      actor: @actor
    )
    |> Ash.create!()
  end

  defp create_run(attrs) do
    TestRun.create(Map.merge(%{type: :system, trigger: :manual}, attrs), actor: @actor)
  end

  test "create accepts target_id, schedule_id and self_update_ran" do
    target = create_target()

    schedule =
      Schedule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "run-sched-#{System.unique_integer([:positive])}",
          cron_schedule: "0 * * * *",
          test_type: :system,
          target_id: target.id
        },
        actor: @actor
      )
      |> Ash.create!()

    assert {:ok, run} =
             create_run(%{
               target_id: target.id,
               schedule_id: schedule.id,
               self_update_ran: false,
               config: %{"target_snapshot" => %{"proxy_host" => "10.0.0.9"}}
             })

    assert run.target_id == target.id
    assert run.schedule_id == schedule.id
    assert run.self_update_ran == false
  end

  test "all three new attributes are nilable (pre-027 rows)" do
    assert {:ok, run} = create_run(%{})
    assert run.target_id == nil
    assert run.schedule_id == nil
    assert run.self_update_ran == nil
  end

  test "deleting a target nilifies run.target_id but the snapshot survives" do
    target = create_target()

    {:ok, run} =
      create_run(%{
        target_id: target.id,
        config: %{"target_snapshot" => %{"proxy_host" => "10.0.0.9", "proxy_port" => 8888}}
      })

    assert :ok = Ash.destroy(target, actor: @actor)

    {:ok, reloaded} = Ash.get(TestRun, run.id, actor: @actor)
    assert reloaded.target_id == nil
    assert reloaded.config["target_snapshot"]["proxy_host"] == "10.0.0.9"
  end
end
