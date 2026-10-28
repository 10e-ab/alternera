defmodule AlterneraProxy.Repo.Migrations.BackfillTestHostPattern do
  @moduledoc """
  Fills the new `tests.host_pattern` column from each test's conditions,
  by the rule `AlterneraProxy.Testing.TestHost.derived_pattern/1` states:
  the first enabled `host` condition that names a host (`equals` an exact
  host, `wildcard` any tier but any-host, `regex` a `^` expression), else
  the host of the first enabled `url` condition with a literal operator
  (`equals`, `equals_without_query`, `starts_with` with a path), else
  `nil` — any host — and the test id is logged at info level.

  The conditions stay as they are: a lifted `host` condition is a harmless
  duplicate of the column (the editor's next save drops it), and compiled
  modules, which still evaluate the conditions, keep answering as before.

  Every row is written, `nil` included, whatever the column held. The
  column predates this feature on some installs (`20250921195025`, a 2025
  host-pattern feature whose attribute was removed without dropping the
  column), and a value left from it would otherwise become a live host
  filter the test's owner never set. The number of such legacy values
  replaced is logged. Rows are read in chunks of 500 by id.

  `down` sets the column back to `nil` everywhere.

  Written by hand: a data migration, the column itself comes from
  `mix ash.codegen test_host_pattern`.
  """

  use Ecto.Migration

  require Logger

  alias AlterneraProxy.Testing.TestHost

  @chunk 500

  def up, do: backfill(repo())

  def down, do: Enum.each(statements(:down), &execute/1)

  @doc "The plain-SQL statements of a direction (`up` is Elixir: `backfill/1`)."
  def statements(:down), do: ["UPDATE tests SET host_pattern = NULL"]

  @doc """
  Sets `host_pattern` on every test to what its conditions pin it to
  (`nil` where they pin nothing), replacing any value already there.
  Public so a test can run it against the sandboxed repo. Returns
  `%{lifted: n, any_host: n, legacy_replaced: n}`.
  """
  def backfill(repo), do: backfill(repo, nil, %{lifted: 0, any_host: 0, legacy_replaced: 0})

  defp backfill(repo, after_id, counts) do
    case chunk(repo, after_id) do
      [] ->
        Logger.info(
          "BackfillTestHostPattern: #{counts.lifted} test(s) given a host, " <>
            "#{counts.any_host} left as any host, " <>
            "#{counts.legacy_replaced} legacy host_pattern value(s) replaced"
        )

        counts

      rows ->
        derived =
          Enum.map(rows, fn [id, conditions, old] ->
            {id, TestHost.derived_pattern(conditions), old}
          end)

        write(repo, derived)

        any_host = for {id, nil, _old} <- derived, do: id

        Enum.each(any_host, fn id ->
          Logger.info("BackfillTestHostPattern: test #{uuid(id)} left as any host")
        end)

        legacy =
          for {id, new, old} <- derived, is_binary(old), old != new do
            Logger.info(
              "BackfillTestHostPattern: test #{uuid(id)} had legacy host_pattern " <>
                "#{inspect(old)}, now #{inspect(new)}"
            )

            id
          end

        [last_id | _] = List.last(rows)

        backfill(repo, last_id, %{
          lifted: counts.lifted + length(derived) - length(any_host),
          any_host: counts.any_host + length(any_host),
          legacy_replaced: counts.legacy_replaced + length(legacy)
        })
    end
  end

  defp chunk(repo, nil) do
    repo.query!(
      "SELECT id, conditions, host_pattern FROM tests ORDER BY id LIMIT $1",
      [@chunk]
    ).rows
  end

  defp chunk(repo, after_id) do
    repo.query!(
      "SELECT id, conditions, host_pattern FROM tests WHERE id > $1 ORDER BY id LIMIT $2",
      [after_id, @chunk]
    ).rows
  end

  defp write(repo, derived) do
    ids = Enum.map(derived, fn {id, _new, _old} -> id end)
    patterns = Enum.map(derived, fn {_id, new, _old} -> new end)

    repo.query!(
      """
      UPDATE tests SET host_pattern = v.pattern
      FROM unnest($1::uuid[], $2::text[]) AS v(id, pattern)
      WHERE tests.id = v.id
      """,
      [ids, patterns]
    )

    :ok
  end

  defp uuid(<<_::128>> = id), do: Ecto.UUID.load!(id)
  defp uuid(id), do: inspect(id)
end
