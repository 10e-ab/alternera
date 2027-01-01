defmodule Alternera.Accounts.Changes.InvalidateApiKeyCache do
  @moduledoc """
  Drops cached API key authentications when a key is disabled, re-roled or
  deleted.

  `AlterneraWeb.Plugs.CachedApiKeyAuth` caches successful authentications
  (in `Alternera.Accounts.ApiKeyCache`)
  for `api_key_cache_ttl_ms` (60s by default) so MCP's rapid tool calls don't
  re-query on every request. Nothing invalidated that cache — entries were only
  removed when a later lookup happened to find them expired — so deleting or
  disabling a key left it working for the rest of the minute.

  Invalidation is by user rather than by key: the cache is keyed on the raw API
  key, which never reaches the database (only a hash is stored), so a revoked
  key cannot be located from the record. Every cached key for that user is
  dropped and re-verified on the next call.

  Mirrors `InvalidateClientAuthCache`: resource-level rather than at the call
  sites, and in `after_transaction` so the cache is cleared only once the write
  has committed.

  Attached to `ApiKey` for its creation, updates and removal (a new key is in
  no cache, but what answers while the database is away is told of it:
  `Accounts.Hooks.user_access_changed/1`), and to `User` for its destroy
  and `:update_admin_status` — the action that carries `disabled`. Disabling a
  person is a bigger hammer than revoking one key, and without it their cached
  keys stayed valid for the rest of the TTL. Also on `:console_reset_password`
  and `:admin_set_password`, which set `must_change_password`: the router
  refuses such a user's key on `/api` and `/mcp`, and a cached key would
  otherwise skip that check until it expired. It is deliberately *not* on every
  User update: `record_sign_in`, `update_preferences` and `set_current_tenant`
  fire during ordinary UI use and would flush the cache for unrelated activity.
  """

  use Ash.Resource.Change

  alias Alternera.Accounts.ApiKeyCache
  alias Alternera.Accounts.Hooks

  # Contributes no attribute changes, only a hook, so the actions carrying it
  # stay atomic rather than each needing `require_atomic? false`.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, opts, _context) do
    # `:user_id` on ApiKey, `:id` when attached to User itself.
    field = Keyword.get(opts, :field, :user_id)

    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        # Prefer the changeset data: the user a key belongs to cannot change on
        # update, and data is present for destroy where the result may be
        # stripped.
        user_id = get_in_record(changeset.data, field) || get_in_record(record, field)
        if changeset.action_type != :create, do: ApiKeyCache.invalidate_user(user_id)
        if user_id, do: Hooks.user_access_changed(user_id)
        result

      _changeset, result ->
        result
    end)
  end

  defp get_in_record(%{} = record, field), do: Map.get(record, field)
  defp get_in_record(_, _), do: nil
end
