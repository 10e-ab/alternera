defmodule ReactiveProxy.Observatory.PullWorkerProbeTest do
  @moduledoc """
  Tests for the 027 PullWorker self-update capability probe: the pull →
  deps → compile chain runs only on a git checkout with mix available;
  otherwise the worker logs, skips straight to TestWorker, and records
  `self_update_ran: false` on the run.
  """
  use ReactiveProxy.DataCase, async: false
  use Oban.Testing, repo: ReactiveProxy.ObanRepo

  @moduletag :use_oban_repo

  import ExUnit.CaptureLog

  alias ReactiveProxy.Observatory.PullWorker
  alias ReactiveProxy.Observatory.Target
  alias ReactiveProxy.Observatory.TestRun
  alias ReactiveProxy.Observatory.TestWorker

  @actor ReactiveProxy.SystemActor.new()

  setup do
    features = Application.get_env(:reactive_proxy, :features, %{})
    Application.put_env(:reactive_proxy, :features, Map.put(features, :observatory_enabled, true))
    source_root = Application.get_env(:reactive_proxy, :observatory_source_root)

    on_exit(fn ->
      Application.put_env(:reactive_proxy, :features, features)
      Application.put_env(:reactive_proxy, :observatory_source_root, source_root)
    end)

    target =
      Target
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "pw-target-#{System.unique_integer([:positive])}",
          proxy_host: "127.0.0.1",
          phoenix_host: "127.0.0.1"
        },
        actor: @actor
      )
      |> Ash.create!()

    {:ok, target: target}
  end

  defp tmp_root do
    dir =
      Path.join(
        System.tmp_dir!(),
        "pw-probe-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  describe "self_update_capable?/1" do
    test "true for a git checkout with mix on PATH" do
      assert PullWorker.self_update_capable?(File.cwd!())
    end

    test "false when the root has no .git" do
      refute PullWorker.self_update_capable?(tmp_root())
    end

    test "true for a git WORKTREE checkout (.git is a file, not a dir)" do
      root = tmp_root()
      File.write!(Path.join(root, ".git"), "gitdir: /somewhere/.git/worktrees/x\n")
      assert PullWorker.self_update_capable?(root)
    end

    test "a runner-bundle manifest overrides everything: never self-update a baked release" do
      # Even with .git + mix + git present (e.g. a debug base image that
      # leaked them), the manifest is authoritative
      root = tmp_root()
      File.mkdir_p!(Path.join(root, ".git"))

      runner_root = Application.get_env(:reactive_proxy, :observatory_runner_root)
      manifest_dir = tmp_root()
      File.write!(Path.join(manifest_dir, "RUNNER_MANIFEST"), "runner_version=1\nmix_env=dev\n")

      on_exit(fn ->
        Application.put_env(:reactive_proxy, :observatory_runner_root, runner_root)
      end)

      Application.put_env(:reactive_proxy, :observatory_runner_root, manifest_dir)

      refute PullWorker.self_update_capable?(root)
    end
  end

  describe "compiled-mode skip path" do
    test "manual run skips self-update, enqueues TestWorker, records self_update_ran: false",
         %{target: target} do
      # Test env runs with logger level :none; raise it so capture_log sees
      # the skip notice. Scoped to the MODULE, not the primary level, which is
      # global: raising that spills every other test's and every background
      # worker's info logs into the suite output.
      Logger.put_module_level(ReactiveProxy.Observatory.PullWorker, :info)
      on_exit(fn -> Logger.delete_module_level(ReactiveProxy.Observatory.PullWorker) end)

      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      log =
        capture_log(fn ->
          Oban.Testing.with_testing_mode(:manual, fn ->
            assert :ok =
                     perform_job(PullWorker, %{
                       "test_type" => "system",
                       "trigger" => "manual",
                       "target_id" => target.id
                     })

            assert_enqueued(worker: TestWorker)
          end)
        end)

      assert log =~ "skipping self-update"

      {:ok, [run]} = TestRun.by_type(:system, actor: @actor)
      assert run.self_update_ran == false
      assert run.target_id == target.id
      assert is_map(run.config) and is_map(run.config["target_snapshot"])
    end
  end

  describe "recording what a run was asked to execute" do
    test "a load run records its protocols and payloads on the ROW", %{target: target} do
      # The UI cannot see the Oban job's args, so a queued run could not say
      # what it was going to run — and an earlier run list guessed.
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "load",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "protocols" => ["http", "https"],
                   "payloads" => ["small"]
                 })

        {:ok, [run]} = TestRun.by_type(:load, actor: @actor)
        assert run.config["protocols"] == ["http", "https"]
        assert run.config["payloads"] == ["small"]
      end)
    end

    test "a system run records the files it was told to run", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "system",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "test_files" => ["system_test/proxy_flow_test.exs"]
                 })

        {:ok, [run]} = TestRun.by_type(:system, actor: @actor)
        assert run.config["test_files"] == ["system_test/proxy_flow_test.exs"]
      end)
    end

    test "a whole-suite system run records no file list", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "system",
                   "trigger" => "manual",
                   "target_id" => target.id
                 })

        {:ok, [run]} = TestRun.by_type(:system, actor: @actor)
        refute Map.has_key?(run.config, "test_files")
      end)
    end
  end

  describe "download runs (037)" do
    # Regression: PullWorker refused "download" outright, so clicking Run
    # Download in the Observatory enqueued a job that errored before any run
    # row existed — the UI showed nothing at all.
    test "a download trigger creates a run of the right type and leg", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "download",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "protocol" => "http2"
                 })

        {:ok, [run]} = TestRun.by_type(:download, actor: @actor)
        assert run.type == :download
        assert run.protocol == "http2"
        assert run.config["protocol"] == "http2"

        # `protocol` (singular) must survive into the worker's args, or the
        # run executes a different leg than the one it was created for.
        assert_enqueued(
          worker: TestWorker,
          args: %{"run_id" => run.id, "test_type" => "download", "protocol" => "http2"}
        )
      end)
    end

    test "a both trigger creates the FIRST leg's run and records the request", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "download",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "protocol" => "both"
                 })

        {:ok, [run]} = TestRun.by_type(:download, actor: @actor)
        # The row never says "both": that is a request, not a result. The
        # second leg is TestWorker's follow-on run.
        assert run.protocol == "http1"
        assert run.config["protocol"] == "both"
      end)
    end

    test "an unknown leg is refused before a run row exists", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:error, {:unknown_download_protocol, "gopher"}} =
                 perform_job(PullWorker, %{
                   "test_type" => "download",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "protocol" => "gopher"
                 })

        assert {:ok, []} = TestRun.by_type(:download, actor: @actor)
      end)
    end

    test "no protocol at all falls back to a leg rather than failing", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "download",
                   "trigger" => "manual",
                   "target_id" => target.id
                 })

        {:ok, [run]} = TestRun.by_type(:download, actor: @actor)
        assert run.protocol == "http1"
      end)
    end
  end

  describe "conformance suites" do
    test "a multi-suite trigger creates the FIRST suite's run and keeps the list in config",
         %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "conformance",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "suites" => ["h2spec-reverse", "testssl-reverse", "h2spec-reverse"]
                 })

        {:ok, [run]} = TestRun.by_type(:conformance, actor: @actor)
        assert run.protocol == "h2spec-reverse"
        assert run.config["suite"] == "h2spec-reverse"
        assert run.config["suites"] == ["h2spec-reverse", "testssl-reverse"]

        # The rest of the batch is the TestWorker's job (one run per suite,
        # in order) — the list travels in its args.
        assert_enqueued(
          worker: TestWorker,
          args: %{
            "run_id" => run.id,
            "test_type" => "conformance",
            "suites" => ["h2spec-reverse", "testssl-reverse", "h2spec-reverse"]
          }
        )
      end)
    end

    test "a single-suite trigger keeps the single-suite config shape", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "conformance",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "suite" => "testssl-reverse"
                 })
      end)

      {:ok, [run]} = TestRun.by_type(:conformance, actor: @actor)
      assert run.protocol == "testssl-reverse"
      assert run.config["suite"] == "testssl-reverse"
      refute Map.has_key?(run.config, "suites")
    end

    test "an unknown suite anywhere in the list refuses the whole batch", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:error, {:unknown_conformance_suite, "nope"}} =
                 perform_job(PullWorker, %{
                   "test_type" => "conformance",
                   "trigger" => "manual",
                   "target_id" => target.id,
                   "suites" => ["h2spec-reverse", "nope"]
                 })

        refute_enqueued(worker: TestWorker, args: %{"suites" => ["h2spec-reverse", "nope"]})
      end)

      assert {:ok, []} = TestRun.by_type(:conformance, actor: @actor)
    end
  end

  describe "dev-checkout path" do
    test "manual run records self_update_ran: true and enqueues TestWorker", %{target: target} do
      Application.put_env(:reactive_proxy, :observatory_source_root, File.cwd!())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "system",
                   "trigger" => "manual",
                   "target_id" => target.id
                 })

        assert_enqueued(worker: TestWorker)
      end)

      {:ok, [run]} = TestRun.by_type(:system, actor: @actor)
      assert run.self_update_ran == true
      assert run.target_id == target.id
    end
  end

  describe "target resolution" do
    test "falls back to the local target when no target_id arg is given" do
      local =
        Target
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "pw-local-#{System.unique_integer([:positive])}",
            is_local: true,
            proxy_host: "127.0.0.1",
            phoenix_host: "127.0.0.1"
          },
          actor: @actor
        )
        |> Ash.create!()

      Application.put_env(:reactive_proxy, :observatory_source_root, tmp_root())

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(PullWorker, %{
                   "test_type" => "system",
                   "trigger" => "manual"
                 })
      end)

      {:ok, [run]} = TestRun.by_type(:system, actor: @actor)
      assert run.target_id == local.id
    end
  end
end
