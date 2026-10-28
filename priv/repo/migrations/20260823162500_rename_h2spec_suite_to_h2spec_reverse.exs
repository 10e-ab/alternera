defmodule AlterneraProxy.Repo.Migrations.RenameH2specSuiteToH2specReverse do
  use Ecto.Migration

  # The reverse h2spec conformance suite was registered as the bare `h2spec`
  # while its sibling was `h2spec-forward`; every other paired suite names its
  # door on both sides (`testssl-reverse`, `http11probe-reverse`,
  # `http-garden-reverse`). Renaming the suite id moves three things at once —
  # the report file names on disk, the Observatory's run history, and the
  # baseline the forward suite diffs against — so historical rows have to move
  # with it or the run list shows a suite nobody can select any more and the
  # run-to-run diff of the first renamed run finds no predecessor.
  #
  # Three columns carry the id: `observatory_test_runs.protocol`, the
  # `"suite"` key of that table's `config` json, and the `"suite"` /
  # `"suites"` keys of `observatory_schedules.options` (a schedule may name
  # several suites; only the exact element is rewritten).

  def up, do: rename_suite("h2spec", "h2spec-reverse")

  def down, do: rename_suite("h2spec-reverse", "h2spec")

  defp rename_suite(from, to) do
    execute """
    UPDATE observatory_test_runs SET protocol = '#{to}' WHERE protocol = '#{from}'
    """

    execute """
    UPDATE observatory_test_runs
       SET config = jsonb_set(config, '{suite}', '"#{to}"')
     WHERE config->>'suite' = '#{from}'
    """

    execute """
    UPDATE observatory_test_runs
       SET config = jsonb_set(
             config,
             '{suites}',
             (SELECT jsonb_agg(CASE WHEN s = '"#{from}"'::jsonb THEN '"#{to}"'::jsonb ELSE s END)
                FROM jsonb_array_elements(config->'suites') AS s)
           )
     WHERE jsonb_typeof(config->'suites') = 'array'
       AND config->'suites' @> '["#{from}"]'
    """

    execute """
    UPDATE observatory_schedules
       SET options = jsonb_set(options, '{suite}', '"#{to}"')
     WHERE options->>'suite' = '#{from}'
    """

    execute """
    UPDATE observatory_schedules
       SET options = jsonb_set(
             options,
             '{suites}',
             (SELECT jsonb_agg(CASE WHEN s = '"#{from}"'::jsonb THEN '"#{to}"'::jsonb ELSE s END)
                FROM jsonb_array_elements(options->'suites') AS s)
           )
     WHERE jsonb_typeof(options->'suites') = 'array'
       AND options->'suites' @> '["#{from}"]'
    """
  end
end
