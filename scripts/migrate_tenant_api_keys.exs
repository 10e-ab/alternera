# One-off migration script: backfill user_id on API keys that were created
# before user_id became required.
#
# Must be run BEFORE applying migration:
#   20260314193433_make_tenant_id_optional_user_id_required.exs
#
# Usage:
#   mix run scripts/migrate_tenant_api_keys.exs
#
# Safe to run multiple times (idempotent — skips keys that already have user_id).

require Ash.Query
require Logger

alias ReactiveProxy.Accounts.{ApiKey, UserTenantMembership}
alias ReactiveProxy.Repo

IO.puts("=== migrate_tenant_api_keys.exs ===")
IO.puts("Backfilling user_id on API keys that have none.\n")

# 1. Load all keys with no user_id
keys =
  ApiKey
  |> Ash.Query.filter(is_nil(user_id))
  |> Ash.read!(authorize?: false)

if keys == [] do
  IO.puts("Nothing to do — all API keys already have a user_id.")
  System.halt(0)
end

IO.puts("Found #{length(keys)} key(s) to migrate.")

# 2. Build a cache: tenant_id → first tenant_admin user_id
tenant_ids = keys |> Enum.map(& &1.tenant_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

admin_by_tenant =
  Enum.reduce(tenant_ids, %{}, fn tenant_id, acc ->
    memberships =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant_id and role == :tenant_admin and not disabled)
      |> Ash.Query.limit(1)
      |> Ash.read!(authorize?: false)

    case memberships do
      [%{user_id: uid} | _] -> Map.put(acc, tenant_id, uid)
      [] -> acc
    end
  end)

# 3. Migrate each key
{ok_count, skip_count, error_count} =
  Enum.reduce(keys, {0, 0, 0}, fn key, {ok, skip, err} ->
    cond do
      is_nil(key.tenant_id) ->
        IO.puts("  SKIP  #{key.id} — no tenant_id, cannot resolve user")
        {ok, skip + 1, err}

      not Map.has_key?(admin_by_tenant, key.tenant_id) ->
        IO.puts("  ERROR #{key.id} — tenant #{key.tenant_id} has no tenant_admin user")
        {ok, skip, err + 1}

      true ->
        user_id = admin_by_tenant[key.tenant_id]

        case Repo.query(
               "UPDATE api_keys SET user_id = $1 WHERE id = $2",
               [Ecto.UUID.dump!(user_id), Ecto.UUID.dump!(key.id)]
             ) do
          {:ok, %{num_rows: 1}} ->
            IO.puts("  OK    #{key.id} (tenant #{key.tenant_id}) → user #{user_id}")
            {ok + 1, skip, err}

          other ->
            Logger.error("Failed to update key #{key.id}: #{inspect(other)}")
            {ok, skip, err + 1}
        end
    end
  end)

IO.puts("\nDone. ok=#{ok_count}  skipped=#{skip_count}  errors=#{error_count}")

if error_count > 0 do
  IO.puts("\nERRORS detected — fix the issues above before running the migration.")
  System.halt(1)
end
