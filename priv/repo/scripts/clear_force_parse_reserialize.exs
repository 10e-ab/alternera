#
# Feature 024 T080 — clear `force_parse_reserialize` on every tenant.
#
# Per the Phase E plan the legacy parse-and-reserialize H2 path is being
# deleted (T074). This backfill flips `force_parse_reserialize` to `false`
# on every tenant so that, after the path is gone, no tenant is configured
# to request a code path that no longer exists.
#
# Safe to run before path deletion: PathSelector still honours
# `force_parse_reserialize: false` — it just stops routing to legacy.
#
# Idempotent: running it twice produces the same result.
#
# Usage:
#
#     mix run priv/repo/scripts/clear_force_parse_reserialize.exs
#

require Logger

alias ReactiveProxy.Accounts.Tenant

actor = ReactiveProxy.SystemActor.new()

tenants = Ash.read!(Tenant, actor: actor)

{updated, skipped} =
  Enum.reduce(tenants, {0, 0}, fn tenant, {updated_acc, skipped_acc} ->
    if tenant.force_parse_reserialize do
      tenant
      |> Ash.Changeset.for_update(:update_protocol, %{force_parse_reserialize: false})
      |> Ash.update!(actor: actor)

      Logger.info("[clear_fpr] tenant #{tenant.id}: force_parse_reserialize=false")
      {updated_acc + 1, skipped_acc}
    else
      Logger.debug("[clear_fpr] tenant #{tenant.id}: already false")
      {updated_acc, skipped_acc + 1}
    end
  end)

IO.puts(
  "[clear_fpr] complete: #{updated} tenant(s) updated, #{skipped} already false, #{length(tenants)} total"
)
