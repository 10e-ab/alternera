defmodule Alternera.Mcp.ObservatoryToolsTest do
  @moduledoc """
  MCP tests for the 027 Observatory target/schedule tools per
  `specs/027-observatory-compiled-mode/contracts/mcp_and_ui.md`:

  - `list_targets` returns names/hosts/key booleans — never key material.
  - `list_schedules` returns cron/type/target-name rows.
  - the run tools resolve the optional `target` name argument (unknown and
    disabled names are refused; a resolved target lands in PullWorker args).

  Plain-map actor with an api-key role, same approach as
  `ReverseProxyToolsTest`. The feature-flag override is scoped to the test
  process (`Licensing.put_test_override/2`), and the Oban assertions read the
  sandboxed ObanRepo, so this can stay async.
  """
  use Alternera.DataCase, async: true
  use Oban.Testing, repo: Alternera.ObanRepo

  @moduletag :use_oban_repo

  alias Alternera.Mcp.ObservatoryTools
  alias Alternera.Observatory.PullWorker
  alias Alternera.Observatory.Schedule
  alias Alternera.Observatory.Target
  alias Alternera.Observatory.TestRun

  @system_actor Alternera.SystemActor.new()

  setup do
    features = Application.get_env(:alternera, :features, %{})

    # `super_admin_bypass` alongside `observatory_enabled`: since
    # `Alternera.Checks.ApiKeyRole` now requires the LICENSED bypass
    # (`Alternera.Policies.SuperAdminCheck`) for a `:super_admin` key on
    # a tenant-less action like these, `actor(:super_admin)` needs it turned
    # on for every test in this file, not opted into per test.
    Alternera.Licensing.put_test_override(
      :features,
      features |> Map.put(:observatory_enabled, true) |> Map.put(:super_admin_bypass, true)
    )
  end

  # Observatory tools are tenant-less (no `tenant:` is ever passed to
  # `run_tool` below), so `ApiKeyRole` falls back to the key's own stored
  # role for every role except `:super_admin` — which still needs a real,
  # licensed super admin behind it (see the check's moduledoc). A bare map
  # actor is enough for the other roles; `:super_admin` needs a real user.
  defp actor(:super_admin) do
    user = Alternera.TestHelpers.create_user(%{is_super_admin: true})
    Alternera.TestHelpers.with_api_key(user, :super_admin)
  end

  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run_tool(action, args, role \\ :developer) do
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
    test "requires super_admin (option B: operator-level data)" do
      for role <- [:log_viewer, :developer, :tenant_admin] do
        assert {:error, %Ash.Error.Forbidden{}} = run_tool(:list_targets, %{}, role)
        assert {:error, %Ash.Error.Forbidden{}} = run_tool(:list_schedules, %{}, role)
      end
    end

    test "returns target rows without key material" do
      target = create_target(%{system_api_key: "secret-sys", load_api_key: "secret-load"})

      assert {:ok, %{targets: targets}} = run_tool(:list_targets, %{}, :super_admin)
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

      assert {:ok, %{schedules: schedules}} = run_tool(:list_schedules, %{}, :super_admin)
      row = Enum.find(schedules, &(&1.id == schedule.id))

      assert row.cron_schedule == "0 2 * * *"
      assert row.test_type == "load"
      assert row.target == target.name
      assert row.enabled == true
    end
  end

  describe "target snapshot redaction in run payloads" do
    setup do
      run =
        TestRun.create(
          %{
            type: :system,
            trigger: :manual,
            config: %{
              "target_snapshot" => %{
                "name" => "staging-eu",
                "proxy_host" => "10.9.9.9",
                "proxy_port" => 8888,
                "phoenix_scheme" => "http",
                "phoenix_host" => "10.9.9.9",
                "phoenix_port" => 4000
              }
            }
          },
          actor: @system_actor
        )
        |> elem(1)

      {:ok, run: run}
    end

    test "lesser roles get the target NAME but not its host topology", %{run: run} do
      assert {:ok, %{runs: runs}} =
               run_tool(:list_test_runs, %{limit: 5, detail: true}, :log_viewer)

      row = Enum.find(runs, &(&1.id == run.id))

      assert row.target == "staging-eu"
      assert row.target_snapshot == %{"name" => "staging-eu"}
      refute inspect(row.config) =~ "10.9.9.9"
    end

    test "super_admin sees the full snapshot", %{run: run} do
      assert {:ok, %{runs: runs}} =
               run_tool(:list_test_runs, %{limit: 5, detail: true}, :super_admin)

      row = Enum.find(runs, &(&1.id == run.id))

      assert row.target_snapshot["proxy_host"] == "10.9.9.9"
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

    test "a non-local target requires super_admin (option B)" do
      target = create_target(%{})

      assert {:error, message} =
               run_tool(:run_system_tests, %{mode: :all, target: target.name}, :developer)

      assert to_string_error(message) =~ "super_admin"
    end

    test "a named non-local target lands in the PullWorker args for super_admin" do
      target = create_target(%{})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} =
                 run_tool(:run_system_tests, %{mode: :all, target: target.name}, :super_admin)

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

    test "a named LOCAL target is allowed for developer (equivalent to the default)" do
      local =
        create_target(%{name: "local-#{System.unique_integer([:positive])}", is_local: true})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} =
                 run_tool(:run_system_tests, %{mode: :all, target: local.name}, :developer)

        assert_enqueued(worker: PullWorker, args: %{"target_id" => local.id})
      end)
    end

    test "no target argument omits target_id (PullWorker defaults to local)" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} = run_tool(:run_system_tests, %{mode: :all})

        assert [job] = all_enqueued(worker: PullWorker)
        refute Map.has_key?(job.args, "target_id")
      end)
    end

    test "manual MCP runs carry triggered_by attribution in the args" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} = run_tool(:run_system_tests, %{mode: :all})

        assert [job] = all_enqueued(worker: PullWorker)
        assert %{"via" => "mcp", "api_key_role" => "developer"} = job.args["triggered_by"]
      end)
    end
  end

  describe "load presets (spec 047)" do
    test "list_load_test_options lists the pipeline presets" do
      assert {:ok, %{presets: presets}} = run_tool(:list_load_test_options, %{})
      assert Map.has_key?(presets, "pipeline-smoke")
    end

    test "a preset needs no protocols and is carried to the run" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} = run_tool(:run_load_test, %{preset: "pipeline-smoke"})

        assert [job] = all_enqueued(worker: PullWorker)
        assert job.args["preset"] == "pipeline-smoke"
        assert job.args["test_type"] == "load"
        refute Map.has_key?(job.args, "protocols")
      end)
    end

    test "list_test_runs returns the pipeline axes and filters on them" do
      for {profile, door} <- [{"transform:full", "reverse"}, {"none", "reverse"}] do
        {:ok, _} =
          TestRun.create(
            %{
              type: :load,
              trigger: :manual,
              protocol: "http2",
              door: door,
              pipeline_profile: profile,
              pipeline_mode: "interpreted"
            },
            actor: @system_actor
          )
      end

      assert {:ok, %{runs: [run]}} =
               run_tool(:list_test_runs, %{type: :load, pipeline_profile: "transform:full"})

      assert %{
               protocol: "http2",
               door: "reverse",
               pipeline_profile: "transform:full",
               pipeline_mode: "interpreted"
             } =
               run

      assert {:ok, %{count: 2}} =
               run_tool(:list_test_runs, %{type: :load, door: "reverse", protocol: "http2"})
    end

    test "a single pipeline run: one profile, door and mode reach the run config" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} =
                 run_tool(:run_load_test, %{
                   protocols: ["http2"],
                   pipeline_profiles: ["transform:full"],
                   doors: ["reverse"],
                   modes: ["compiled"]
                 })

        assert [job] = all_enqueued(worker: PullWorker)

        assert %{
                 "protocols" => ["http2"],
                 "pipeline_profiles" => ["transform:full"],
                 "doors" => ["reverse"],
                 "modes" => ["compiled"]
               } = job.args

        refute Map.has_key?(job.args, "preset")
      end)
    end

    test "pipeline axes are checked: unknown names, and doors or modes without a profile" do
      assert {:error, message} =
               run_tool(:run_load_test, %{protocols: ["http"], pipeline_profiles: ["made_up"]})

      assert inspect(message) =~ "Invalid pipeline_profiles: made_up"

      assert {:error, message} =
               run_tool(:run_load_test, %{protocols: ["http"], doors: ["reverse"]})

      assert inspect(message) =~ "at least one pipeline profile"
    end

    # The script expands the multiplier unquoted: words after a number would
    # become options of load_test.exs (`--label ../x` writes the report
    # outside its folder).
    test "a multiplier that is not a plain number is refused and queues nothing" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        for bad <- ["1 --label ../../tmp/x", "100000", "1e3", "-1", "0", "*"] do
          assert {:error, message} =
                   run_tool(:run_load_test, %{protocols: ["http"], multiplier: bad})

          assert inspect(message) =~ "Invalid multiplier"
        end

        assert all_enqueued(worker: PullWorker) == []

        assert {:ok, %{status: "queued"}} =
                 run_tool(:run_load_test, %{protocols: ["http"], multiplier: " 0.5 "})

        assert [job] = all_enqueued(worker: PullWorker)
        assert job.args["multiplier"] == "0.5"
      end)
    end

    test "an unknown preset is refused, and so is a run with neither protocols nor preset" do
      assert {:error, message} = run_tool(:run_load_test, %{preset: "pipeline-everything"})
      assert inspect(message) =~ "Unknown preset"

      assert {:error, message} = run_tool(:run_load_test, %{})
      assert inspect(message) =~ "at least one protocol"
    end
  end

  describe "conformance suites" do
    test "list_conformance_suites returns the registry" do
      assert {:ok, %{suites: suites}} = run_tool(:list_conformance_suites, %{})
      assert Enum.any?(suites, &(&1.id == "h2spec-reverse"))
      assert Enum.all?(suites, &is_binary(&1.description))
    end

    test "run_conformance_tests defaults to h2spec and enqueues a conformance PullWorker" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued", suite: "h2spec-reverse"}} =
                 run_tool(:run_conformance_tests, %{})

        assert_enqueued(
          worker: PullWorker,
          args: %{
            "test_type" => "conformance",
            "trigger" => "manual",
            "suite" => "h2spec-reverse"
          }
        )
      end)
    end

    test "sections pass through to the job args" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: "queued"}} =
                 run_tool(:run_conformance_tests, %{
                   suite: "h2spec-reverse",
                   sections: ["http2/6.5"]
                 })

        assert [job] = all_enqueued(worker: PullWorker)
        assert job.args["sections"] == ["http2/6.5"]
      end)
    end

    @tag :capture_log
    test "a case pattern h2spec would read as a flag is refused without enqueuing" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        for args <- [
              %{sections: ["http2/6.5", "-h"]},
              %{exclude_cases: ["hpack -p 6379"]}
            ] do
          assert {:error, message} = run_tool(:run_conformance_tests, args)
          assert to_string_error(message) =~ "Invalid case pattern"
        end

        assert all_enqueued(worker: PullWorker) == []
      end)
    end

    test "unknown suite is refused without enqueuing" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:error, message} = run_tool(:run_conformance_tests, %{suite: "nope"})
        assert to_string_error(message) =~ "Unknown conformance suite"
        assert all_enqueued(worker: PullWorker) == []
      end)
    end

    test "refused while a conformance run is active" do
      # A freshly created run is :pending, which already counts as active.
      TestRun.create!(%{type: :conformance, protocol: "h2spec-reverse", trigger: :manual},
        actor: @system_actor
      )

      assert {:error, message} = run_tool(:run_conformance_tests, %{})
      assert to_string_error(message) =~ "already running"
    end
  end

  # MCP error results can be raw strings or Ash error structs depending on
  # the failure path — normalize for message assertions.
  defp to_string_error(message) when is_binary(message), do: message
  defp to_string_error(message), do: inspect(message)
end
