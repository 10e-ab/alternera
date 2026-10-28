defmodule AlterneraProxy.Repo.Migrations.BackfillHostlessTestHosts do
  @moduledoc """
  Gives a host to the tests that have none but whose conditions name one:
  mocks and spies created from an exchange after `BackfillTestHostPattern`
  ran, before the seed filled `host_pattern` itself.

  Only rows whose `host_pattern` is `NULL` are read, and each gets
  `AlterneraProxy.Testing.TestHost.derived_pattern/1` of its conditions:
  the host of its first enabled `host` condition, else of its first
  literal `url` condition, with the port when it is not the scheme's
  default. A test whose conditions name no host stays any host.

  Matching does not change. The host index already files a test without a
  host under that same derived pattern (`TestHost.index_pattern/1`); the
  column now says so, and the editor shows the host instead of Any host.

  `down` does nothing: it cannot tell a filled row from one an operator
  set afterwards, and `NULL` there would match the same requests anyway.

  Written by hand: a data migration. Rows are read in chunks of 500 by id.
  """

  use Ecto.Migration

  require Logger

  alias AlterneraProxy.Testing.TestHost

  @chunk 500

  def up, do: backfill(repo())

  def down, do: :ok

  @doc """
  Sets `host_pattern` on every test that has none to what its conditions
  pin it to. Public so a test can run it against the sandboxed repo.
  Returns `%{filled: n, any_host: n}`.
  """
  def backfill(repo), do: backfill(repo, nil, %{filled: 0, any_host: 0})

  defp backfill(repo, after_id, counts) do
    case chunk(repo, after_id) do
      [] ->
        Logger.info(
          "BackfillHostlessTestHosts: #{counts.filled} test(s) given a host, " <>
            "#{counts.any_host} left as any host"
        )

        counts

      rows ->
        derived = for [id, conditions] <- rows, do: {id, TestHost.derived_pattern(conditions)}
        filled = for {id, pattern} <- derived, is_binary(pattern), do: {id, pattern}

        write(repo, filled)

        [last_id | _] = List.last(rows)

        backfill(repo, last_id, %{
          filled: counts.filled + length(filled),
          any_host: counts.any_host + length(derived) - length(filled)
        })
    end
  end

  defp chunk(repo, nil) do
    repo.query!(
      "SELECT id, conditions FROM tests WHERE host_pattern IS NULL ORDER BY id LIMIT $1",
      [@chunk]
    ).rows
  end

  defp chunk(repo, after_id) do
    repo.query!(
      """
      SELECT id, conditions FROM tests
       WHERE host_pattern IS NULL AND id > $1
       ORDER BY id LIMIT $2
      """,
      [after_id, @chunk]
    ).rows
  end

  defp write(_repo, []), do: :ok

  defp write(repo, filled) do
    repo.query!(
      """
      UPDATE tests SET host_pattern = v.pattern
      FROM unnest($1::uuid[], $2::text[]) AS v(id, pattern)
      WHERE tests.id = v.id AND tests.host_pattern IS NULL
      """,
      [Enum.map(filled, &elem(&1, 0)), Enum.map(filled, &elem(&1, 1))]
    )

    :ok
  end
end
