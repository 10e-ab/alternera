defmodule Alternera.Repo.Migrations.RenameStoredClientNames do
  @moduledoc """
  Rewrites the names that stored documents carry from before "proxy user"
  and "caller" became "client": step settings, plugin ids, condition types,
  templates, a script's `req.caller`, saved searches, table layouts,
  workbench keys, links to the tenant page's renamed tabs and the prefix of
  a client's usage reference.

  Data only: no table or column changes. Recorded pipeline executions
  (`pipeline_executions.summary`) and recorded test results keep what they
  recorded. A document is rewritten as text, so a name is renamed wherever
  it stands in it, whole words only.

  Down puts the old names back, with two losses: a saved search's three old
  fields (`proxy_user_name`, `proxy_user`, `caller`) all became `client`,
  and all come back as `caller`; a table layout that showed both old client
  columns shows one after up, and comes back with that one.
  """

  use Ecto.Migration

  # {table, column, cast back to}: every stored pipeline, test, trigger and
  # draft document. `nil` is a text column.
  @documents [
    {"pipelines", "before", "jsonb"},
    {"pipelines", "after", "jsonb"},
    {"pipelines", "implementation", "jsonb"},
    {"pipelines", "on_error", "jsonb"},
    {"pipelines", "conditions", "jsonb"},
    {"pipelines_versions", "changes", "jsonb"},
    {"pipeline_releases", "items", "jsonb"},
    {"pipeline_releases", "pinned_tests", "jsonb"},
    {"pipeline_releases", "pinned_triggers", "jsonb"},
    {"pipeline_release_activations", "items", "jsonb"},
    {"editing_drafts", "document", "jsonb"},
    {"pipeline_tests", "input", "jsonb"},
    {"pipeline_tests", "expectations", "jsonb"},
    {"pipeline_tests_versions", "changes", "jsonb"},
    {"pipeline_triggers", "inputs", "jsonb"},
    {"pipeline_triggers", "source_settings", "jsonb"},
    {"tests", "conditions", "jsonb"},
    {"tests_versions", "changes", "jsonb"},
    {"pipeline_recipes", "pipeline_text", nil},
    {"pipeline_recipes", "tests_text", nil},
    {"pipeline_recipes_versions", "changes", "jsonb"}
  ]

  # {pattern, replacement} as PostgreSQL regular expressions (`\\m`, `\\M`:
  # start and end of a word), in order. The patterns match a JSON document
  # and a YAML text alike: the quotes around a name are not part of them.
  @up [
    {~S'("requested_at": (?:"[^"]*"|null), )"proxy_user_id"', ~S'\1"client_id"'},
    {~S"\maccess_proxy_user_names\M", "access_client_names"},
    {~S"\maccess_proxy_users\M", "access_clients"},
    {~S"\mproxy_user_id\M", "as_client_id"},
    {~S"\mproxy_user_name\M", "as_client_name"},
    {~S"\massert_caller\M", "pass_client_identity"},
    {~S"\mno_proxy_user\M", "no_client"},
    {~S"\mcaller_group\M", "client_group"},
    {~S"\mcaller_scope\M", "client_scope"},
    {~S'(\mtype"?: ?"?)proxy_user\M', ~S"\1client"},
    {~S"\$\{caller\.key\M", "${client.ref"},
    {~S"\$\{caller\.", "${client."},
    {~S"\mreq\.caller\M", "req.client"}
  ]

  @down [
    {~S'"client_id"(: (?:"[^"]*"|null), "client_ip")', ~S'"proxy_user_id"\1'},
    {~S"\maccess_client_names\M", "access_proxy_user_names"},
    {~S"\maccess_clients\M", "access_proxy_users"},
    {~S"\mas_client_id\M", "proxy_user_id"},
    {~S"\mas_client_name\M", "proxy_user_name"},
    {~S"\mpass_client_identity\M", "assert_caller"},
    {~S"\mno_client\M", "no_proxy_user"},
    {~S"\mclient_group\M", "caller_group"},
    {~S"\mclient_scope\M", "caller_scope"},
    {~S'(\mtype"?: ?"?)client\M', ~S"\1proxy_user"},
    {~S"\$\{client\.ref\M", "${caller.key"},
    {~S"\$\{client\.", "${caller."},
    {~S"\mreq\.client\M", "req.caller"}
  ]

  # A copy of a recorded exchange (`ExchangeSnapshot`) names its client
  # `client_id`, not `as_client_id`. Inside a document it is told from a
  # step's setting by its neighbour: `jsonb` prints an object's keys by
  # length, then by name, so the old key follows `requested_at` and the new
  # one precedes `client_ip`. The first rule of each list does that; these
  # are the columns that hold a copy alone.
  @snapshots [
    {"pipelines", "linked_exchange_snapshot"},
    {"tests", "source_exchange_snapshot"}
  ]
  @snapshot_up [{~S'"proxy_user_id":', ~S'"client_id":'}]
  @snapshot_down [{~S'"client_id"(: (?:"[^"]*"|null), "client_ip")', ~S'"proxy_user_id"\1'}]

  # What a row must hold to be rewritten at all, so the rest are not touched.
  @up_any ~S"proxy_user|caller"
  @down_any ~S"client"

  # A saved search names fields, not settings: `proxy_user_id` is the
  # field `client_id` there.
  @search_up [
    {~S'("field": ")(proxy_user_name|proxy_user|caller)"', ~S'\1client"'},
    {~S'("field": ")proxy_user_id"', ~S'\1client_id"'},
    {~S'"caller":', ~S'"client":'}
  ]

  @search_down [
    {~S'("field": ")client"', ~S'\1caller"'},
    {~S'("field": ")client_id"', ~S'\1proxy_user_id"'},
    {~S'"client":', ~S'"caller":'}
  ]

  # The tenant page's Clients and Tokens tabs had other ids; a stored
  # notification links to one, and a saved Workbench may remember one.
  @tabs_up [
    {~S"tenants_tab=proxy(?![a-z_])", "tenants_tab=clients"},
    {~S"tenants_tab=caller_sign_in(?![a-z_])", "tenants_tab=tokens"}
  ]
  @tabs_down [
    {~S"tenants_tab=clients(?![a-z_])", "tenants_tab=proxy"},
    {~S"tenants_tab=tokens(?![a-z_])", "tenants_tab=caller_sign_in"}
  ]

  # The tables that record a client's usage reference.
  @references ~w(client_quota_usage http_exchanges pipeline_executions)

  def up do
    for {table, column, type} <- @documents, do: rewrite(table, column, type, @up, @up_any)

    for {table, column} <- @snapshots,
        do: rewrite(table, column, "jsonb", @snapshot_up, "proxy_user_id")

    rewrite("saved_searches", "query_structure", "jsonb", @search_up, @up_any)

    rewrite(
      "saved_workbenches",
      "snapshot",
      "jsonb",
      [{~S'"proxy-user:', ~S'"client:'}],
      "proxy-user:"
    )

    rewrite("saved_workbenches", "snapshot", "jsonb", @tabs_up, "tenants_tab=")
    rewrite("notifications", "link", nil, @tabs_up, "tenants_tab=")
    layout_keys(%{"proxy-user" => "client", "caller" => "client"})
    organize_by("caller", "client")

    for table <- @references, do: reference_prefix(table, "user:", "client:")
  end

  def down do
    for table <- @references, do: reference_prefix(table, "client:", "user:")

    organize_by("client", "caller")
    layout_keys(%{"client" => "caller"})
    rewrite("notifications", "link", nil, @tabs_down, "tenants_tab=")
    rewrite("saved_workbenches", "snapshot", "jsonb", @tabs_down, "tenants_tab=")

    rewrite(
      "saved_workbenches",
      "snapshot",
      "jsonb",
      [{~S'"client:', ~S'"proxy-user:'}],
      "client:"
    )

    rewrite("saved_searches", "query_structure", "jsonb", @search_down, @down_any)

    for {table, column} <- @snapshots,
        do: rewrite(table, column, "jsonb", @snapshot_down, "client_id")

    for {table, column, type} <- @documents, do: rewrite(table, column, type, @down, @down_any)
  end

  defp rewrite(table, column, type, rules, any) do
    text = if type, do: "#{column}::text", else: column

    expression =
      Enum.reduce(rules, text, fn {pattern, replacement}, acc ->
        "regexp_replace(#{acc}, #{literal(pattern)}, #{literal(replacement)}, 'g')"
      end)

    cast = if type, do: "(#{expression})::#{type}", else: expression

    execute """
    UPDATE #{table}
    SET #{column} = #{cast}
    WHERE #{text} ~ #{literal(any)}
      AND #{text} IS DISTINCT FROM #{expression}
    """
  end

  # A layout's columns are `jsonb[]`, each with the column's `key`: the
  # slug of its label. Two old columns can become one; the second is
  # dropped.
  defp layout_keys(renames) do
    cases =
      Enum.map_join(renames, " ", fn {from, to} ->
        "WHEN #{literal(from)} THEN #{literal(to)}"
      end)

    keys = Enum.map_join(Map.keys(renames), ", ", &literal/1)

    execute """
    UPDATE table_layouts AS layout
    SET columns = COALESCE((
      SELECT array_agg(renamed.entry ORDER BY renamed.position)
      FROM (
        SELECT DISTINCT ON (entry ->> 'key') entry, position
        FROM (
          SELECT
            CASE
              WHEN col ->> 'key' IN (#{keys})
              THEN jsonb_set(col, '{key}', to_jsonb(CASE col ->> 'key' #{cases} END))
              ELSE col
            END AS entry,
            position
          FROM unnest(layout.columns) WITH ORDINALITY AS listed(col, position)
        ) AS mapped
        ORDER BY entry ->> 'key', position
      ) AS renamed
    ), ARRAY[]::jsonb[])
    WHERE EXISTS (
      SELECT 1 FROM unnest(layout.columns) AS col WHERE col ->> 'key' IN (#{keys})
    )
    """

    execute """
    UPDATE table_layouts
    SET fill_column = CASE fill_column #{cases} END
    WHERE fill_column IN (#{keys})
    """
  end

  defp organize_by(from, to) do
    execute """
    UPDATE tenants
    SET default_search_organize_by = array_replace(default_search_organize_by, #{literal(from)}, #{literal(to)})
    WHERE #{literal(from)} = ANY(default_search_organize_by)
    """
  end

  defp reference_prefix(table, from, to) do
    execute """
    UPDATE #{table}
    SET client_ref = #{literal(to)} || substr(client_ref, #{String.length(from) + 1})
    WHERE client_ref LIKE #{literal(from <> "%")}
    """
  end

  defp literal(text), do: "'" <> String.replace(text, "'", "''") <> "'"
end
