defmodule Alternera.Accounts.HooksTest do
  @moduledoc """
  `Accounts` calls the parts above the Kernel through `Accounts.Hooks`. The
  callers are tested where they always were, by what a write leaves behind;
  this pins what moved with the inversion: that config names an implementation
  of the whole contract, the order of a deleted tenant's cleanup, and that each
  of its steps fails on its own.

  async: false — the tests swap the `:accounts_hooks` app-env key, which every
  tenant write in the suite reads.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Accounts.Hooks
  alias Alternera.Accounts.TenantDeletion
  alias Alternera.Application.AccountsHooks
  alias Alternera.LogLevelHelpers

  defmodule FailingSteps do
    def tenant_deleted_steps(_tenant_id, _client_ids) do
      test = self()

      [
        {"raises", fn -> raise "boom" end},
        {"exits", fn -> exit(:noproc) end},
        {"runs", fn -> send(test, :ran_after_failures) end}
      ]
    end
  end

  defmodule NoSteps do
    def tenant_deleted_steps(_tenant_id, _client_ids), do: raise("no steps")
  end

  defp use_hooks(module) do
    previous = Application.fetch_env!(:alternera, :accounts_hooks)
    Application.put_env(:alternera, :accounts_hooks, module)
    on_exit(fn -> Application.put_env(:alternera, :accounts_hooks, previous) end)

    # The suite logs at `level: :none`.
    LogLevelHelpers.raise_module_level(TenantDeletion, :error)
  end

  test "config names an implementation of every hook" do
    implementation = Application.fetch_env!(:alternera, :accounts_hooks)
    assert implementation == AccountsHooks

    # `function_exported?/3` is false for a module not loaded yet.
    Code.ensure_loaded!(implementation)

    for {name, arity} <- Hooks.behaviour_info(:callbacks) do
      assert function_exported?(implementation, name, arity), "#{name}/#{arity}"
    end
  end

  test "a deleted tenant's caches go in this order" do
    labels = "t" |> AccountsHooks.tenant_deleted_steps([]) |> Enum.map(&elem(&1, 0))

    assert labels == [
             "settings cache",
             "tenant cache",
             "proxy auth cache",
             "sign-in copy",
             "rate limits",
             "rule evaluator",
             "pipelines cache",
             "other nodes' pipelines",
             "pipeline store",
             "rules runtime",
             "tests runtime",
             "tests storage",
             "client identities",
             "proxy client certs",
             "site cache",
             "certificate cache"
           ]
  end

  test "a step that fails is logged under its label and the next one runs" do
    use_hooks(FailingSteps)

    log = capture_log(fn -> assert TenantDeletion.invalidate_caches("t", []) == :ok end)

    assert log =~ "Tenant cleanup step 'raises' failed: boom"
    assert log =~ "Tenant cleanup step 'exits' exited: :noproc"
    assert_received :ran_after_failures
  end

  test "hooks that cannot answer do not fail a delete that has committed" do
    use_hooks(NoSteps)

    log = capture_log(fn -> assert TenantDeletion.invalidate_caches("t", []) == :ok end)

    assert log =~ "Tenant cleanup step 'cache steps' failed: no steps"
  end
end
