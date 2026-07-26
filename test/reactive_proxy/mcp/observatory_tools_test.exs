defmodule ReactiveProxy.Mcp.ObservatoryToolsTest do
  @moduledoc """
  MCP tests for the 027 Observatory target/schedule tools per
  `specs/027-observatory-compiled-mode/contracts/mcp_and_ui.md`:

  - `list_targets` returns names/hosts/key booleans — never key material.
  - `list_schedules` returns cron/type/target-name rows.
  - the run tools resolve the optional `target` name argument (unknown and
    disabled names are refused; a resolved target lands in PullWorker args).

  Plain-map actor with an api-key role, same approach as
  `ReverseProxyToolsTest`. `async: false` — feature-flag app env is global,
  and Oban assertions use manual testing mode.
  """
  use ReactiveProxy.DataCase, async: false
  use Oban.Testing, repo: ReactiveProxy.ObanRepo

  alias ReactiveProxy.Mcp.ObservatoryTools
  alias ReactiveProxy.Observatory.PullWorker
  alias ReactiveProxy.Observatory.Schedule
  alias ReactiveProxy.Observatory.Target

  @system_actor ReactiveProxy.SystemActor.new()

  setup do
    features = Application.get_env(:reactive_proxy, :features, %{})
    Application.put_env(:reactive_proxy, :features, Map.put(features, :observatory_enabled, true))
    on_exit(fn -> Application.put_env(:reactive_proxy, :features, features) end)
    :ok
  end

  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run_tool(action, args, role \\ :test_admin) do
    ObservatoryTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(role))
    |> Ash.run_action()
  end

  defp create_target(attrs) do
    base = %{
      name: "mcp-target-#{System.unique_integer([:positive])}",
      proxy_host: "127.0.0.1",
      phoenix_host: "127.0.0.1"
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: @system_actor)
    |> Ash.create!()
  end

  describe "list_targets" do
    test "returns target rows without key material" do
      target = create_target(%{system_api_key: "secret-sys", load_api_key: "secret-load"})

      assert {:ok, %{targets: targets}} = run_tool(:list_targets, %{}, :log_viewer)
      row = Enum.find(targets, &(&1.name == target.name))

      assert row.proxy == "127.0.0.1:8888"
      assert row.phoenix == "http://127.0.0.1:4000"
      assert row.has_system_key == true
      assert row.has_load_key == true
      refute Map.has_key?(row, :encrypted_system_api_key)

      refute inspect(targets) =~ "secret-sys"
      refute inspect(targets) =~ "secret-load"
    end
  end

  describe "list_schedules" do
    test "returns schedule rows with target names" do
      target = create_target(%{})

      schedule =
        Schedule
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "mcp-sched-#{System.unique_integer([:positive])}",
            cron_schedule: "0 2 * * *",
            test_type: :load,
            target_id: target.id,
            options: %{"payloads" => ["small"]}
          },
          actor: @system_actor
        )
        |> Ash.create!()

      assert {:ok, %{schedules: schedules}} = run_tool(:list_schedules, %{}, :log_viewer)
      row = Enum.find(schedules, &(&1.id == schedule.id))

      assert row.cron_schedule == "0 2 * * *"
      assert row.test_type == "load"
      assert row.target == target.name
      assert row.enabled == true
    end
  end

  describe "run tools target resolution" do
    test "unknown target name is refused" do
      assert {:error, message} =
               run_tool(:run_system_tests, %{mode: :all, target: "does-not-exist"})

      assert to_string_error(message) =~ "unknown target"
    end

    test "disabled target is refused" do
      target = create_target(%{enabled: false})

      assert {:error, message} = run_tool(:run_system_tests, %{mode: :all, target: target.name})
      assert to_string_error(message) =~ "target disabled"
    end

    test "a named target lands in the PullWorker args" do
      target = create_target(%{})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} =
                 run_tool(:run_system_tests, %{mode: :all, target: target.name})

        assert_enqueued(
          worker: PullWorker,
          args: %{
            "test_type" => "system",
            "trigger" => "manual",
            "target_id" => target.id
          }
        )
      end)
    end

    test "no target argument omits target_id (PullWorker defaults to local)" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} = run_tool(:run_system_tests, %{mode: :all})

        assert [job] = all_enqueued(worker: PullWorker)
        refute Map.has_key?(job.args, "target_id")
      end)
    end
  end

  # MCP error results can be raw strings or Ash error structs depending on
  # the failure path — normalize for message assertions.
  defp to_string_error(message) when is_binary(message), do: message
  defp to_string_error(message), do: inspect(message)
end
