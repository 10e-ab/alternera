defmodule AlterneraProxy.Repo.Migrations.RestrictHostPatterns do
  @moduledoc """
  Rewrites every pipeline's and test's host into the restricted Host field
  (`AlterneraProxy.HostPattern.Upgrade`): a `:port` becomes a Port
  condition, a regular expression spelling one host becomes that host, and
  a `host` condition moves into the Host field. A row already in that form
  is not touched.

  A row whose host cannot be said that way (a glob, a regular expression
  matching more than one host, a `host` condition with `starts_with`,
  `contains` or `regex`, two different hosts) keeps its host and conditions
  as written and is disabled, with a warning in the log and a `system`
  notification on its tenant naming the row and the reason; a row that was
  disabled already gets the log line only. Disabled rows
  stay disabled; enabling one again needs a host the field accepts
  (`Pipelines.Validations.HostPattern`, `Testing.Validations.HostPattern`).

  Rows are read in chunks of 500 by id and written with plain SQL, past
  Ash, so no PaperTrail version records the rewrite: a row's history shows
  its last saved host, and its next save records the rewritten one. `down`
  is a no-op: the rewritten rows match the same requests, and the disabled
  ones are left for their owners.

  Written by hand: a data migration.
  """

  use Ecto.Migration

  require Logger

  alias AlterneraProxy.HostPattern.Upgrade

  @chunk 500

  def up, do: restrict(repo())

  def down, do: :ok

  @doc """
  Runs the rewrite against `repo`. Public so a test can run it against the
  sandboxed repo. Returns `%{rewritten: n, unconvertible: n}` per table.
  """
  def restrict(repo) do
    %{pipelines: run(repo, :pipelines), tests: run(repo, :tests)}
  end

  defp run(repo, table), do: run(repo, table, nil, %{rewritten: 0, unconvertible: 0})

  defp run(repo, table, after_id, counts) do
    case chunk(repo, table, after_id) do
      [] ->
        Logger.info(
          "RestrictHostPatterns: #{table}: #{counts.rewritten} rewritten, " <>
            "#{counts.unconvertible} unconvertible (kept as written, disabled)"
        )

        counts

      rows ->
        counts = Enum.reduce(rows, counts, &row(repo, table, &1, &2))
        [last_id | _] = List.last(rows)
        run(repo, table, last_id, counts)
    end
  end

  defp row(repo, table, [id, tenant_id, name, host_pattern, conditions, enabled], counts) do
    if Upgrade.current?(host_pattern, conditions) do
      counts
    else
      case Upgrade.upgrade(host_pattern, conditions) do
        {:ok, host, new_conditions} ->
          write(repo, table, id, stored_host(table, host), new_conditions)
          %{counts | rewritten: counts.rewritten + 1}

        {:unconvertible, reason} ->
          disable(repo, table, id, tenant_id, name, host_pattern, enabled, reason)
          %{counts | unconvertible: counts.unconvertible + 1}
      end
    end
  end

  # Any host is `*` on a pipeline (the column is required) and nil on a test.
  defp stored_host(:pipelines, :any), do: "*"
  defp stored_host(:tests, :any), do: nil
  defp stored_host(_table, host), do: host

  defp chunk(repo, table, nil) do
    repo.query!(
      "SELECT id, tenant_id, name, host_pattern, conditions, enabled FROM #{table} " <>
        "ORDER BY id LIMIT $1",
      [@chunk]
    ).rows
  end

  defp chunk(repo, table, after_id) do
    repo.query!(
      "SELECT id, tenant_id, name, host_pattern, conditions, enabled FROM #{table} " <>
        "WHERE id > $1 ORDER BY id LIMIT $2",
      [after_id, @chunk]
    ).rows
  end

  defp write(repo, table, id, host, conditions) do
    repo.query!(
      "UPDATE #{table} SET host_pattern = $2, conditions = $3 WHERE id = $1",
      [id, host, conditions]
    )

    :ok
  end

  defp disable(repo, table, id, tenant_id, name, host_pattern, enabled, reason) do
    kind = if table == :pipelines, do: "pipeline", else: "test"

    Logger.warning(
      "RestrictHostPatterns: #{kind} #{uuid(id)} (#{inspect(name)}, host " <>
        "#{inspect(host_pattern)}) disabled: #{reason}"
    )

    # A row its owner had disabled already is left without a notification:
    # nothing changed for it, and enabling it again says why it cannot be.
    if enabled, do: notify_disabled(repo, table, kind, id, tenant_id, name, reason)

    :ok
  end

  defp notify_disabled(repo, table, kind, id, tenant_id, name, reason) do
    repo.query!("UPDATE #{table} SET enabled = false WHERE id = $1", [id])

    repo.query!(
      """
      INSERT INTO notifications
        (category, severity, title, message, link, link_text, reference_id, tenant_id, metadata)
      VALUES ('system', 'warning', $1, $2, $3, $4, $5, $6, '{}'::jsonb)
      ON CONFLICT DO NOTHING
      """,
      [
        "#{String.capitalize(kind)} #{inspect(name)} disabled: host no longer supported",
        "Its host can no longer be written in the Host field (#{reason}). Hosts are now " <>
          "an exact host or *.example.com, with a Port condition for the port. " <>
          "Edit the host, then enable the #{kind} again.",
        "/#{table}/#{uuid(id)}/edit",
        "Edit #{kind}",
        "host_pattern_restriction:#{kind}:#{uuid(id)}",
        tenant_id
      ]
    )

    :ok
  end

  defp uuid(<<_::128>> = id), do: Ecto.UUID.load!(id)
  defp uuid(id), do: to_string(id)
end
