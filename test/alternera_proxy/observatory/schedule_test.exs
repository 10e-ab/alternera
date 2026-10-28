defmodule AlterneraProxy.Observatory.ScheduleTest do
  @moduledoc """
  Resource tests for `Observatory.Schedule` (027): save-time cron validation
  (FR-024), test_type/options constraints, target requirement, and
  restrict-on-delete for referenced targets.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Observatory.Schedule
  alias AlterneraProxy.Observatory.Target

  @actor AlterneraProxy.SystemActor.new()

  defp create_target(attrs \\ %{}) do
    base = %{
      name: "sched-target-#{System.unique_integer([:positive])}",
      proxy_host: "127.0.0.1",
      phoenix_host: "127.0.0.1"
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: @actor)
    |> Ash.create!()
  end

  defp create_schedule(attrs) do
    target_id = Map.get_lazy(attrs, :target_id, fn -> create_target().id end)

    base = %{
      name: "schedule-#{System.unique_integer([:positive])}",
      cron_schedule: "*/2 * * * *",
      test_type: :system,
      target_id: target_id
    }

    Schedule
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: @actor)
    |> Ash.create()
  end

  describe "creation and validation" do
    test "creates a valid schedule with defaults" do
      assert {:ok, schedule} = create_schedule(%{})
      assert schedule.enabled == true
      assert schedule.cron_schedule == "*/2 * * * *"
      assert schedule.test_type == :system
      assert schedule.last_run_at == nil
    end

    test "invalid cron expression is rejected at save time with a field error" do
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               create_schedule(%{cron_schedule: "not a cron"})

      assert Enum.any?(errors, fn error ->
               Map.get(error, :field) == :cron_schedule
             end)
    end

    test "cron with too many fields is rejected" do
      assert {:error, %Ash.Error.Invalid{}} = create_schedule(%{cron_schedule: "* * * * * * *"})
    end

    test "cron_schedule is required" do
      assert {:error, %Ash.Error.Invalid{}} = create_schedule(%{cron_schedule: nil})
    end

    test "invalid cron on update is rejected" do
      {:ok, schedule} = create_schedule(%{})

      assert {:error, %Ash.Error.Invalid{}} =
               schedule
               |> Ash.Changeset.for_update(:update, %{cron_schedule: "61 * * * *"}, actor: @actor)
               |> Ash.update()
    end

    test "test_type is constrained to system/load" do
      assert {:ok, _} = create_schedule(%{test_type: :load})
      assert {:error, %Ash.Error.Invalid{}} = create_schedule(%{test_type: :probe})
    end

    test "target is required" do
      target_id = Ash.UUID.generate()
      assert {:error, %Ash.Error.Invalid{}} = create_schedule(%{target_id: target_id})
    end

    test "options map is stored" do
      options = %{"protocols" => ["http", "https"], "payloads" => ["small"]}
      assert {:ok, schedule} = create_schedule(%{test_type: :load, options: options})
      assert schedule.options == options
    end
  end

  describe "target deletion protection" do
    test "destroying a target with schedules is refused" do
      target = create_target()
      {:ok, _schedule} = create_schedule(%{target_id: target.id})

      assert {:error, _} = Ash.destroy(target, actor: @actor)
      assert {:ok, _} = Ash.get(Target, target.id, actor: @actor)
    end

    test "destroying a target without schedules succeeds" do
      target = create_target()
      assert :ok = Ash.destroy(target, actor: @actor)
    end
  end

  describe "enable/disable" do
    test "enabled can be toggled" do
      {:ok, schedule} = create_schedule(%{})

      assert {:ok, updated} =
               schedule
               |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: @actor)
               |> Ash.update()

      assert updated.enabled == false
    end
  end
end
