#
# Backfill the derived streaming flags on every tenant.
#
# Computes `body_inspection_required` and `body_mutation_required` per tenant by
# inspecting that tenant's rules, mocks, and tests via
# `ReactiveProxy.Settings.TenantFlags.compute/1` (feature 023, task T030). For
# tenants where `body_mutation_required` ends up true, also sets
# `force_parse_reserialize: true` so the streaming path won't be picked.
#
# Idempotent: running it twice produces the same result. Safe to run on every
# deploy.
#
# Usage:
#
#     mix run priv/repo/scripts/backfill_tenant_streaming_flags.exs
#
# Requires `ReactiveProxy.Settings.TenantFlags` to be compiled (T030). Until
# T030 lands, this script will exit with a helpful error.
#

require Logger

alias ReactiveProxy.Accounts.Tenant

unless Code.ensure_loaded?(ReactiveProxy.Settings.TenantFlags) do
  IO.puts(:stderr, """
  ReactiveProxy.Settings.TenantFlags is not compiled yet. This module is
  introduced by feature 023 task T030. Run this backfill only after T030
  lands.
  """)

  System.halt(1)
end

actor = ReactiveProxy.SystemActor.new()

tenants = Ash.read!(Tenant, actor: actor)

{updated, skipped} =
  Enum.reduce(tenants, {0, 0}, fn tenant, {updated_acc, skipped_acc} ->
    %{
      body_inspection_required: inspection?,
      body_mutation_required: mutation?
    } = ReactiveProxy.Settings.TenantFlags.compute(tenant)

    # We deliberately persist only the derived booleans. The PathSelector
    # routes `body_mutation_required: true` tenants to legacy regardless
    # of `force_parse_reserialize`, so we don't auto-flip the operator's
    # `force_parse_reserialize` flag here.
    needs_update? =
      tenant.body_inspection_required != inspection? or
        tenant.body_mutation_required != mutation?

    cond do
      not needs_update? ->
        Logger.debug("[backfill] tenant #{tenant.id}: no change")
        {updated_acc, skipped_acc + 1}

      true ->
        tenant
        |> Ash.Changeset.for_update(:update_basic, %{
          body_inspection_required: inspection?,
          body_mutation_required: mutation?
        })
        |> Ash.update!(actor: actor)

        Logger.info(
          "[backfill] tenant #{tenant.id}: inspection=#{inspection?} mutation=#{mutation?}"
        )

        {updated_acc + 1, skipped_acc}
    end
  end)

IO.puts(
  "[backfill] complete: #{updated} tenant(s) updated, #{skipped} unchanged, #{length(tenants)} total"
)
