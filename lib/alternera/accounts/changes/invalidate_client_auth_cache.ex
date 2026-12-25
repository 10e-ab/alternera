defmodule Alternera.Accounts.Changes.InvalidateClientAuthCache do
  @moduledoc """
  Drops a client's cached authentication decisions after the record — or one
  of its IP allowlist entries — changes.

  `Authenticator` caches auth outcomes for `auth_cache_ttl_ms` (5 minutes by
  default). Before this change only one of seven mutation paths invalidated
  that cache, so disabling a client, deleting one, or regenerating its
  password left the old decision live for up to five minutes. Those three are
  precisely the operations someone reaches for when access must stop *now*.

  Invalidation lives here rather than at the call sites because sprinkling it
  after each mutation is how it drifted to one-of-seven in the first place.
  Every caller — LiveView, MCP, JSON:API, seeds — now gets it for free.

  Runs in `after_transaction` rather than `after_action` so the cache is cleared
  only once the write has committed. Clearing inside the transaction leaves a
  window where a concurrent request repopulates the entry from the still-current
  committed row, and the stale entry then outlives the change. Mirrors
  `Alternera.Pipelines.Changes.ClearCacheAfterChange`.

  The cache covers the next sign-in. A forward connection, a tunnel and a
  WebSocket session signed in once, so an update or a removal also closes
  what the client has open (`Hooks.client_access_changed/1`).

  Accepts `field:` naming the attribute holding the client id — `:id` on
  `Client` itself (the default), `:client_id` on `ProxyIpAddress`.
  """

  use Ash.Resource.Change
  require Logger

  alias Alternera.Accounts.Hooks

  # This change contributes no attribute changes — only an after_transaction
  # hook — so it is safe on atomic actions. Without this, Ash cannot prove that
  # and every action carrying it would need `require_atomic? false`.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, opts, _context) do
    field = Keyword.get(opts, :field, :id)

    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        invalidate(changeset, record, field)
        result

      _changeset, result ->
        result
    end)
  end

  defp invalidate(changeset, record, field) do
    # Prefer the changeset's original data. Destroy runs this hook with
    # {:ok, record} like everything else, but on create the data is an empty
    # struct, so fall back to the result — and on update the id never changes,
    # making data the safer of the two.
    client_id = id_from(changeset.data, field) || id_from(record, field)

    case client_id do
      nil ->
        Logger.warning(
          "[InvalidateClientAuthCache] no #{field} available after " <>
            "#{inspect(changeset.action && changeset.action.name)}; auth cache not cleared"
        )

      id ->
        Hooks.client_changed(id)

        # A connection that signed in before this write is not asked again.
        # A credential that was added takes nothing away.
        if changeset.action_type != :create, do: Hooks.client_access_changed(id)
    end
  end

  defp id_from(%{} = record, field), do: Map.get(record, field)
  defp id_from(_, _), do: nil
end
