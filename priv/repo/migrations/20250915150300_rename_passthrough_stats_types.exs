defmodule AlterneraProxy.Repo.Migrations.RenamePassthroughStatsTypes do
  use Ecto.Migration

  def up do
    # First drop the old constraint
    execute "ALTER TABLE passthrough_stats DROP CONSTRAINT IF EXISTS valid_stats_type"

    # Update existing stats_type values to new naming scheme BEFORE adding new constraint
    execute """
    UPDATE passthrough_stats
    SET stats_type = 'https_passthrough'
    WHERE stats_type = 'intentional'
    """

    execute """
    UPDATE passthrough_stats
    SET stats_type = 'http_passthrough'
    WHERE stats_type = 'http'
    """

    execute """
    UPDATE passthrough_stats
    SET stats_type = 'https_fallback'
    WHERE stats_type = 'fallback'
    """

    # Now add the new constraint with updated values
    execute """
    ALTER TABLE passthrough_stats
    ADD CONSTRAINT valid_stats_type
    CHECK (stats_type IN ('https_passthrough', 'https_fallback', 'http_passthrough', 'aggregate'))
    """
  end

  def down do
    # Drop the new constraint
    execute "ALTER TABLE passthrough_stats DROP CONSTRAINT IF EXISTS valid_stats_type"

    # Revert to old naming scheme BEFORE adding old constraint
    execute """
    UPDATE passthrough_stats
    SET stats_type = 'intentional'
    WHERE stats_type = 'https_passthrough'
    """

    execute """
    UPDATE passthrough_stats
    SET stats_type = 'http'
    WHERE stats_type = 'http_passthrough'
    """

    execute """
    UPDATE passthrough_stats
    SET stats_type = 'fallback'
    WHERE stats_type = 'https_fallback'
    """

    # Add back the old constraint
    execute """
    ALTER TABLE passthrough_stats
    ADD CONSTRAINT valid_stats_type
    CHECK (stats_type IN ('intentional', 'fallback', 'http', 'aggregate'))
    """
  end
end
