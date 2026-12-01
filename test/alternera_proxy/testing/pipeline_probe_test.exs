defmodule AlterneraProxy.Testing.PipelineProbeTest do
  @moduledoc """
  `Testing.PipelineProbe`: the reads the pipeline system and load tests make
  over RPC (held bytes, spool files) and the test-mode-only calls that change
  something (the budget limit, a forced sweep, killing the one body holder).

  async: false — the body storage directory is global config.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.BodySpoolHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.ScopedEnv
  alias AlterneraProxy.Testing.PipelineProbe

  @tenant_id "11111111-2222-4333-8444-555555555555"
  @other_tenant_id "66666666-7777-4888-9999-000000000000"

  setup do
    spool_storage()
  end

  defp start_budget(limit) do
    name = :"probe_budget_#{System.unique_integer([:positive])}"
    start_supervised!({HeldBytesBudget, name: name, limit_bytes: limit})
    name
  end

  defp held_file(tenant_id, name, bytes, age_s \\ 0) do
    dir = BodyStorage.date_dir(tenant_id, Date.utc_today())
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, :binary.copy("x", bytes))
    File.touch!(path, System.os_time(:second) - age_s)
    path
  end

  # Parks until killed, holding `bytes` of `budget` for its whole life.
  defp claimant(budget, bytes) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _claim} = HeldBytesBudget.claim(bytes, budget)
        send(parent, {:claimed, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:claimed, ^pid}
    pid
  end

  describe "spool_files/1 and spool_summary/1" do
    test "lists a tenant's held files, not its recorded bodies or another tenant's" do
      held = held_file(@tenant_id, "ex1-held-request_x.bin", 10)
      _recorded = held_file(@tenant_id, "ex2_x.bin", 10)
      _other = held_file(@other_tenant_id, "ex3-held-response_x.bin", 7)

      assert [%{path: path, bytes: 10}] = PipelineProbe.spool_files(@tenant_id)
      assert path == Path.expand(held)

      assert %{files: 2, bytes: 17} = PipelineProbe.spool_summary(:all)
    end

    test "a file it cannot stat still counts, with size 0" do
      held = held_file(@tenant_id, "ex1-held-request_x.bin", 10)
      dir = Path.dirname(held)
      # Searchable for the wildcard listing, but no stat of its entries.
      File.chmod!(dir, 0o444)
      on_exit(fn -> File.chmod(dir, 0o755) end)

      # config/test.exs silences the logger; this line is the contract.
      Logger.put_module_level(PipelineProbe, :error)
      on_exit(fn -> Logger.delete_module_level(PipelineProbe) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert [%{bytes: 0}] = PipelineProbe.spool_files(@tenant_id)
        end)

      assert log =~ "cannot stat spool file"
    end

    test "is empty when nothing is held" do
      assert PipelineProbe.spool_files(@tenant_id) == []
      assert %{files: 0, bytes: 0} = PipelineProbe.spool_summary(:all)
    end
  end

  describe "held_bytes/1" do
    test "reports the budget's limit, bytes and claims" do
      budget = start_budget(1_000)
      _pid = claimant(budget, 300)

      assert %{limit_bytes: 1_000, held_bytes: 300, claims: 1} =
               PipelineProbe.held_bytes(budget)
    end
  end

  describe "with test mode off" do
    test "every call that changes something is refused" do
      ScopedEnv.put_test_override(:test_mode_enabled, false)
      budget = start_budget(1_000)
      pid = claimant(budget, 10)
      old = held_file(@tenant_id, "ex1-held-request_x.bin", 4, 7_200)

      assert {:error, :test_mode_disabled} = PipelineProbe.set_budget_limit(5, budget)
      assert {:error, :test_mode_disabled} = PipelineProbe.sweep_held_files(0)
      assert {:error, :test_mode_disabled} = PipelineProbe.kill_body_holder(budget)

      assert %{limit_bytes: 1_000} = PipelineProbe.held_bytes(budget)
      assert File.exists?(old)
      assert Process.alive?(pid)
    end
  end

  describe "with test mode on" do
    setup do
      ScopedEnv.put_test_override(:test_mode_enabled, true)
      :ok
    end

    test "set_budget_limit/2 replaces the limit and returns the one before" do
      budget = start_budget(1_000)

      assert {:ok, 1_000} = PipelineProbe.set_budget_limit(64, budget)
      assert %{limit_bytes: 64} = PipelineProbe.held_bytes(budget)
      assert {:ok, 64} = PipelineProbe.set_budget_limit(1_000, budget)
    end

    test "set_budget_limit/2 on a budget that is not running is an error" do
      assert {:error, :budget_not_running} =
               PipelineProbe.set_budget_limit(64, :no_such_budget)
    end

    test "sweep_held_files/1 removes held files older than the age" do
      old = held_file(@tenant_id, "ex1-held-request_x.bin", 4, 120)
      young = held_file(@tenant_id, "ex2-held-request_x.bin", 4, 0)

      assert {:ok, %{deleted_count: 1}} = PipelineProbe.sweep_held_files(:timer.seconds(60))

      refute File.exists?(old)
      assert File.exists?(young)
    end

    test "kill_body_holder/1 kills the one claimant and its bytes come back" do
      budget = start_budget(1_000)
      pid = claimant(budget, 300)
      ref = Process.monitor(pid)

      assert {:ok, _pid} = PipelineProbe.kill_body_holder(budget)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      wait_until(fn -> PipelineProbe.held_bytes(budget).claims == 0 end)
    end

    test "kill_body_holder/1 kills nobody when more than one process holds a claim" do
      budget = start_budget(1_000)
      first = claimant(budget, 10)
      second = claimant(budget, 10)

      assert {:error, {:claimants, 2}} = PipelineProbe.kill_body_holder(budget)
      assert Process.alive?(first) and Process.alive?(second)
    end

    test "kill_body_holder/1 with no claim kills nobody" do
      budget = start_budget(1_000)
      assert {:error, {:claimants, 0}} = PipelineProbe.kill_body_holder(budget)
    end
  end

  # Polls a boolean; unlike TestHelpers.assert_eventually, which needs an assert.
  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
