defmodule AlterneraProxy.Repo.Migrations.PipelineBeforeImplementationAfter do
  @moduledoc """
  A pipeline's `on_receive`, `on_send` and `continue` become three
  sections, `before`, `implementation` and `after` (spec 056 S1,
  `Pipelines.Flow`): the pivot step that used to be implicit is written
  into Implementation.

  The sections are added as plain `jsonb` arrays by hand, as the old ones
  were: a migration's `{:array, :map}` would make `jsonb[]`, which the data
  step cannot write. The data step between the add and the drop applies
  the rule `Pipelines.Flow.from_legacy/3` applies to an older export and a
  stored version:

    * `continue: true` → Before `on_receive`, Implementation
      `[Continue]`, After `on_send`
    * `continue: false`, the pipeline's host reaches a site with an
      upstream (or no reverse site at all: the forward proxy always has
      one) → Before `on_receive`, Implementation `[Upstream]`, After
      `on_send`
    * `continue: false`, its host reaches only answer-only sites →
      Implementation `on_receive` (its steps make the response), After
      `on_send`

  A pipeline another pipeline calls needs no row of its own: a Call runs
  a callee's Before, own Implementation steps and After and skips its
  pivot, which is what a call did with the old lists.

  Whether a host reaches an answer-only site is `Pipelines.SiteUpstream`'s
  rule: at least one of the tenant's reverse-site hostnames matches the
  host pattern and every matching one belongs to a site with no upstream.
  The pivot gets the id `continue` or `upstream`, or `<plugin>-<n>` when a
  step already uses it. Each converted pipeline is logged with the row it
  took. The conversion and the decision are written out here rather than
  called (only the host pattern match itself is `HostPattern.match?/3`'s),
  so a later change to `Flow` or `SiteUpstream` does not change what this
  migration did; `FlowMigrationTest` compares the two.

  Versions (`pipelines_versions.changes`) keep their stored shape; every
  reader converts one written before the sections
  (`Pipelines.Flow.version_changes/2`).

  Compiled versions embed the prepared steps, so they are deleted with
  their status rows (each tenant runs interpreted until it compiles
  again), and proxy-user pins to a compiled version are cleared; a pin
  forcing interpreted evaluation (0) is kept.

  `down` joins the sections back: with a pivot, Before to `on_receive`,
  After to `on_send`, `continue` true for a Continue (a pivot alone in a
  Try loses the Try and its catches, logged); without one, Before and
  Implementation to `on_receive`, After to `on_send`.
  """

  use Ecto.Migration

  require Logger

  @sections ~w(before implementation after)

  def up do
    for section <- @sections do
      execute ~s(ALTER TABLE pipelines ADD COLUMN "#{section}" jsonb NOT NULL DEFAULT '[]'::jsonb)
    end

    flush()

    convert_pipelines(repo())
    clear_compiled()

    alter table(:pipelines) do
      remove :continue
      remove :on_receive
      remove :on_send
    end
  end

  def down do
    execute "ALTER TABLE pipelines ADD COLUMN on_receive jsonb NOT NULL DEFAULT '[]'::jsonb"
    execute "ALTER TABLE pipelines ADD COLUMN on_send jsonb NOT NULL DEFAULT '[]'::jsonb"
    execute "ALTER TABLE pipelines ADD COLUMN continue boolean NOT NULL DEFAULT false"

    flush()

    join_pipelines(repo())
    clear_compiled()

    for section <- @sections do
      execute ~s(ALTER TABLE pipelines DROP COLUMN "#{section}")
    end
  end

  @doc """
  The data step of `up`: fills the sections of every pipeline whose
  sections are all empty from its old columns. Returns `[{pipeline_id,
  row}]`, `row` one of `:continue`, `:upstream`, `:answer_only` (a test
  runs it too).
  """
  def convert_pipelines(repo) do
    %{rows: rows} =
      repo.query!("""
      SELECT id, tenant_id, host_pattern, on_receive, on_send, continue
        FROM pipelines
       WHERE "before" = '[]'::jsonb AND "implementation" = '[]'::jsonb AND "after" = '[]'::jsonb
      """)

    {converted, _hostnames} =
      Enum.map_reduce(rows, %{}, fn [id, tenant_id, host_pattern, on_receive, on_send, continue?],
                                    hostnames ->
        {tenant_rows, hostnames} = tenant_hostnames(repo, tenant_id, hostnames)

        row =
          cond do
            continue? == true -> :continue
            upstream?(tenant_rows, host_pattern) -> :upstream
            true -> :answer_only
          end

        {before, implementation, after_nodes} =
          sections(List.wrap(on_receive), List.wrap(on_send), row)

        repo.query!(
          ~s(UPDATE pipelines SET "before" = $1, "implementation" = $2, "after" = $3 WHERE id = $4),
          [before, implementation, after_nodes, id]
        )

        Logger.info(
          "Pipeline #{Ecto.UUID.load!(id)} (tenant #{Ecto.UUID.load!(tenant_id)}, host " <>
            "#{inspect(host_pattern)}): converted to sections by the #{row} row"
        )

        {{Ecto.UUID.load!(id), row}, hostnames}
      end)

    converted
  end

  defp sections(on_receive, on_send, :answer_only), do: {[], on_receive, on_send}

  defp sections(on_receive, on_send, row) do
    plugin = Atom.to_string(row)

    pivot = %{
      "id" => pivot_id(plugin, on_receive ++ on_send),
      "plugin" => plugin,
      "settings" => %{}
    }

    {on_receive, [pivot], on_send}
  end

  defp pivot_id(plugin, nodes) do
    taken = MapSet.new(ids(nodes))

    if MapSet.member?(taken, plugin) do
      1
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(&"#{plugin}-#{&1}")
      |> Enum.find(&(not MapSet.member?(taken, &1)))
    else
      plugin
    end
  end

  # Every node id at every depth (`Pipelines.Node.ids/1`).
  defp ids(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &ids/1)

  defp ids(%{} = node) do
    own = if is_binary(node["id"]), do: [node["id"]], else: []

    children =
      List.wrap(node["steps"]) ++
        List.wrap(node["otherwise"]) ++
        Enum.flat_map(List.wrap(node["branches"]), &List.wrap(&1["steps"])) ++
        Enum.flat_map(List.wrap(node["catches"]), &List.wrap(&1["steps"]))

    own ++ ids(children)
  end

  defp ids(_other), do: []

  defp tenant_hostnames(repo, tenant_id, cache) do
    case Map.fetch(cache, tenant_id) do
      {:ok, rows} ->
        {rows, cache}

      :error ->
        %{rows: rows} =
          repo.query!(
            """
            SELECT h.hostname, h.wildcard, s.upstream_host IS NOT NULL
              FROM reverse_site_hostnames h
              JOIN reverse_sites s ON s.id = h.reverse_site_id
             WHERE h.tenant_id = $1
            """,
            [tenant_id]
          )

        {rows, Map.put(cache, tenant_id, rows)}
    end
  end

  # `Pipelines.SiteUpstream.decide/2`: no matching hostname, or one of a
  # site with an upstream.
  defp upstream?(rows, host_pattern) do
    matched =
      Enum.filter(rows, fn [hostname, wildcard?, _up] ->
        host =
          if wildcard?,
            do: "site-upstream-probe." <> String.trim_leading(hostname, "*."),
            else: hostname

        AlterneraProxy.HostPattern.match?(host_pattern, host)
      end)

    matched == [] or Enum.any?(matched, fn [_hostname, _wildcard?, up?] -> up? end)
  end

  @doc "The data step of `down`: the sections joined back into the old columns."
  def join_pipelines(repo) do
    %{rows: rows} = repo.query!(~s(SELECT id, "before", "implementation", "after" FROM pipelines))

    Enum.each(rows, fn [id, before, implementation, after_nodes] ->
      {on_receive, on_send, continue?} =
        join(
          List.wrap(before),
          List.wrap(implementation),
          List.wrap(after_nodes),
          Ecto.UUID.load!(id)
        )

      repo.query!(
        "UPDATE pipelines SET on_receive = $1, on_send = $2, continue = $3 WHERE id = $4",
        [on_receive, on_send, continue?, id]
      )
    end)
  end

  defp join(before, [node | _] = implementation, after_nodes, id) do
    cond do
      pivot_kind(node) != nil ->
        {before, after_nodes, pivot_kind(node) == "continue"}

      pivot_try?(node) ->
        Logger.warning(
          "Pipeline #{id}: the Try #{inspect(node["id"])} around its pivot and its catches " <>
            "have no place in the old shape and are dropped"
        )

        {before, after_nodes, pivot_kind(hd(node["steps"])) == "continue"}

      true ->
        {before ++ implementation, after_nodes, false}
    end
  end

  defp join(before, [], after_nodes, _id), do: {before, after_nodes, false}

  defp pivot_kind(%{"plugin" => plugin} = node) when plugin in ["continue", "upstream"] do
    if node["enabled"] == false or Map.has_key?(node, "type"), do: nil, else: plugin
  end

  defp pivot_kind(_node), do: nil

  defp pivot_try?(%{"type" => "try", "steps" => [step]} = node),
    do: node["enabled"] != false and pivot_kind(step) != nil

  defp pivot_try?(_node), do: false

  defp clear_compiled do
    execute "DELETE FROM compiled_pipeline_modules"
    execute "DELETE FROM pipeline_compilation_status"

    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end
end
