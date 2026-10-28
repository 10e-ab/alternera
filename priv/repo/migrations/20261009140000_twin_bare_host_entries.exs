defmodule AlterneraProxy.Repo.Migrations.TwinBareHostEntries do
  @moduledoc """
  The tenant host lists (`ignored_hosts`, `recorded_hosts`,
  `save_large_payload_to_file_domains`) are matched by `HostPattern` from
  044 on, where a bare `example.com` matches only that host. It used to
  match every host below it as well. So the meaning of every stored list
  is kept, each bare entry gets its `*.` twin beside it:

      ["MS.com.", "*.old.com"]  ->  ["ms.com", "*.ms.com", "*.old.com"]

  Every entry is trimmed, lowercased and loses one trailing dot. An entry
  gets a twin when it has no `*`, no `:` and does not end in an all-digit
  label. A single label such as `localhost` is twinned too (`*.localhost`
  is a valid wildcard, and the bare entry used to cover `x.localhost`).
  An IPv4 address (`*.10.0.0.1` is not a wildcard) and an IPv6 literal
  get none. Neither does an entry with a port (`localhost:9999`): the old
  matcher compared it with a port-free host, so it matched nothing, and a
  twin would widen it. A twin already in the list is not added again, and
  duplicates the lowercasing creates collapse to their first place.
  Empty entries are dropped.

  `tenants_versions.changes` is not rewritten: history keeps the strings
  as they were written.

  The TLS skip-verification list and the upstream client-certificate host
  lists are not rewritten: their `*.x` entries keep their text and widen
  from one label below `x` to any depth. `up` logs each tenant's such
  entries at warning level so the operator sees what widened.

  `down` removes every `*.x` whose bare `x` is in the same list; the
  lowercasing stays.

  Written by hand: no resource attribute changed, so `mix ash.codegen` has
  nothing to generate.
  """

  use Ecto.Migration

  require Logger

  @lists ["ignored_hosts", "recorded_hosts", "save_large_payload_to_file_domains"]

  def up do
    Enum.each(statements(:up), &execute/1)
    log_widened_wildcards()
  end

  def down do
    Enum.each(statements(:down), &execute/1)
  end

  @doc "The statements that rewrite the lists, for `up` or `down` (a test runs them too)."
  def statements(:up), do: Enum.map(@lists, &twin_statement/1)
  def statements(:down), do: Enum.map(@lists, &untwin_statement/1)

  @doc """
  The query naming, per tenant, the `*.` entries whose reach widens:
  rows of `[tenant_id, list, [entries]]`.
  """
  def widened_wildcards_query do
    """
    SELECT t.id::text, 'ssl_skip_verification_hostnames',
           ARRAY(SELECT e FROM unnest(t.ssl_skip_verification_hostnames) AS e
                 WHERE btrim(e) LIKE '*.%')
      FROM tenants t
     WHERE EXISTS (SELECT 1 FROM unnest(t.ssl_skip_verification_hostnames) AS e
                   WHERE btrim(e) LIKE '*.%')
    UNION ALL
    SELECT c.tenant_id::text, 'upstream_client_certificates.host_patterns (' || c.name || ')',
           ARRAY(SELECT e FROM unnest(c.host_patterns) AS e WHERE btrim(e) LIKE '*.%')
      FROM upstream_client_certificates c
     WHERE EXISTS (SELECT 1 FROM unnest(c.host_patterns) AS e WHERE btrim(e) LIKE '*.%')
    """
  end

  defp log_widened_wildcards do
    %{rows: rows} = repo().query!(widened_wildcards_query(), [], log: false)

    Enum.each(rows, fn [tenant_id, list, entries] ->
      Logger.warning(
        "Tenant #{tenant_id}: #{list} entries #{inspect(entries)} widen from one label " <>
          "to any depth below the domain (044 host patterns); review them"
      )
    end)
  end

  # The list normalised, each eligible bare entry followed by its twin,
  # duplicates collapsed to their first place.
  defp twin_statement(column) do
    """
    UPDATE tenants SET #{column} = (
      WITH norm AS (
        -- A `^` entry is a regular expression, which these lists never
        -- accepted: it is kept exactly as written (lowercasing would turn
        -- \\D into \\d) and gets no twin.
        SELECT e.ord,
               CASE WHEN btrim(e.entry) LIKE '^%' THEN btrim(e.entry)
                    ELSE regexp_replace(lower(btrim(e.entry)), '\\.$', '') END AS entry
          FROM unnest(#{column}) WITH ORDINALITY AS e(entry, ord)
      ),
      expanded AS (
        SELECT n.ord * 2 AS pos, n.entry FROM norm n WHERE n.entry <> ''
        UNION ALL
        SELECT n.ord * 2 + 1, '*.' || n.entry FROM norm n
         WHERE n.entry <> ''
           AND strpos(n.entry, '*') = 0
           AND n.entry NOT LIKE '^%'
           AND strpos(n.entry, ':') = 0
           AND n.entry !~ '(^|\\.)[0-9]+$'
      )
      SELECT coalesce(array_agg(d.entry ORDER BY d.pos), '{}'::text[])
        FROM (SELECT x.entry, min(x.pos) AS pos FROM expanded x GROUP BY x.entry) d
    )
    WHERE #{column} IS NOT NULL AND cardinality(#{column}) > 0
    """
  end

  defp untwin_statement(column) do
    """
    UPDATE tenants SET #{column} = (
      SELECT coalesce(array_agg(e.entry ORDER BY e.ord), '{}'::text[])
        FROM unnest(#{column}) WITH ORDINALITY AS e(entry, ord)
       WHERE NOT (e.entry LIKE '*.%' AND substr(e.entry, 3) = ANY(#{column}))
    )
    WHERE #{column} IS NOT NULL AND cardinality(#{column}) > 0
    """
  end
end
