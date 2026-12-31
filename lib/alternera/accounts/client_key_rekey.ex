defmodule Alternera.Accounts.ClientKeyRekey do
  @moduledoc """
  Brings the stored hashes of client keys under the server key in use
  (`Accounts.ClientKeyHash`): those from before a server key was used, and
  those under a `CLOAK_KEY` that was replaced. Run when the application
  starts, and safe to run again or on several nodes at once: a row is written
  only while it still holds the hash that was read.

  It covers the keys, the removed keys, and the hashes of keys nobody has
  (`ClientUse.UnknownKey`). Of the last, one under a replaced server key
  follows the removed key it belongs to; one that belongs to none cannot be
  made anew, names no key, and goes with its retention.

  Written with SQL, so that a key's log (its versions) does not show a change
  nobody made.
  """

  require Logger

  alias Alternera.Accounts.ClientKeyHash
  alias Alternera.Repo

  @batch 500

  @type summary :: %{rekeyed: non_neg_integer(), failed: non_neg_integer()}

  @doc "Rekeys what is not under the server key in use, and answers the counts."
  @spec run() :: summary()
  def run do
    # The keys first: one removed meanwhile is then among the removed ones.
    summary =
      for table <- ["client_api_keys", "client_api_keys_removed"],
          row <- rows(table),
          reduce: %{rekeyed: 0, failed: 0} do
        summary -> Map.update!(summary, rekey(table, row), &(&1 + 1))
      end

    unknown = rekey_unknown(0)

    if summary != %{rekeyed: 0, failed: 0} or unknown > 0 do
      Logger.info(
        "[ClientKeyRekey] #{summary.rekeyed} client key hash(es) brought under the server key " <>
          "in use, #{summary.failed} failed; #{unknown} hash(es) of keys nobody has"
      )
    end

    summary
  end

  defp rows(table) do
    query!(
      "SELECT id, tenant_id, key_hash, digest_encrypted FROM #{table} WHERE NOT starts_with(key_hash, $1)",
      [ClientKeyHash.prefix()]
    )
  end

  defp rekey(table, [id, tenant_id, old, sealed]) do
    with {:ok, digest} <- ClientKeyHash.open(old, sealed),
         new = ClientKeyHash.stored(digest),
         {:ok, _result} <-
           Repo.query(
             "UPDATE #{table} SET key_hash = $1, digest_encrypted = $2 WHERE id = $3 AND key_hash = $4",
             [new, ClientKeyHash.seal(digest), id, old]
           ) do
      if table == "client_api_keys_removed", do: move_unknown(tenant_id, old, new)
      :rekeyed
    else
      {:error, reason} ->
        Logger.error(
          "[ClientKeyRekey] #{table} #{Ecto.UUID.load!(id)} keeps its old hash, and stops " <>
            "working when the retired CLOAK_KEY is taken away: #{inspect(reason)}"
        )

        :failed
    end
  end

  # The hashes from before the server key, a batch of different ones at a time.
  defp rekey_unknown(done) do
    hashes =
      query!(
        "SELECT DISTINCT tenant_id, key_hash FROM client_unknown_keys WHERE key_hash ~ '^[0-9a-f]{64}$' LIMIT $1",
        [@batch]
      )

    for [tenant_id, old] <- hashes do
      {:ok, digest} = ClientKeyHash.open(old, nil)
      move_unknown(tenant_id, old, ClientKeyHash.stored(digest))
    end

    if length(hashes) < @batch,
      do: done + length(hashes),
      else: rekey_unknown(done + length(hashes))
  end

  # The day may already have a row under the new hash: they are added up.
  defp move_unknown(tenant_id, old, new) do
    query!(
      """
      WITH moved AS (
        DELETE FROM client_unknown_keys WHERE tenant_id = $1 AND key_hash = $2 RETURNING *
      )
      INSERT INTO client_unknown_keys AS u (tenant_id, day, key_hash, address, refused, last_at)
      SELECT tenant_id, day, $3, address, refused, last_at FROM moved
      ON CONFLICT (tenant_id, day, key_hash, address)
      DO UPDATE SET refused = u.refused + EXCLUDED.refused,
                    last_at = GREATEST(u.last_at, EXCLUDED.last_at)
      """,
      [tenant_id, old, new]
    )
  end

  defp query!(sql, params), do: Repo.query!(sql, params).rows
end
