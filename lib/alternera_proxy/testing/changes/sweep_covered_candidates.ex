defmodule AlterneraProxy.Testing.Changes.SweepCoveredCandidates do
  @moduledoc """
  Re-applies ignore rules to existing update candidates when the rules change.

  Ignore rules are mostly written while reviewing a diff, i.e. *after* the
  candidates they cover were detected. Without this hook those candidates stay
  pending — the test keeps its "update available" badge and its place in the
  review queue until someone opens each one and watches it resolve itself.
  Nothing that needs no action should be offered as work, so a rule change
  sweeps the candidates it now covers.

  Attached at resource level rather than at the call sites so every surface
  that can write rules — the tests LiveViews, the tenant settings tab, JSON:API
  and MCP — is covered.

  Options:

    - `scope: :test` — sweeps the record's own candidates (on `Testing.Test`)
    - `scope: :tenant` — sweeps every test in the tenant (on `Accounts.Tenant`),
      since a tenant-wide rule can cover candidates of any test

  The sweep itself runs in `AlterneraProxy.Workers.CandidateSweepWorker` so a
  rule toggle never waits on it, and only after the write has committed so the
  worker reads the new rules.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Workers.CandidateSweepWorker

  # Contributes no attribute changes, only a hook, so the actions carrying it
  # stay atomic rather than each needing `require_atomic? false`.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :ignored_diff_patterns) do
      scope = Keyword.get(opts, :scope, :test)

      Ash.Changeset.after_transaction(changeset, fn
        _changeset, {:ok, record} = result ->
          enqueue(scope, record)
          result

        _changeset, result ->
          result
      end)
    else
      changeset
    end
  end

  defp enqueue(:tenant, record), do: CandidateSweepWorker.enqueue_tenant(record.id)

  defp enqueue(:test, record),
    do: CandidateSweepWorker.enqueue_test(record.tenant_id, record.id)
end
