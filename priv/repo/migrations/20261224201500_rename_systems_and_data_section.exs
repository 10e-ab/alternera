defmodule Alternera.Repo.Migrations.RenameSystemsAndDataSection do
  @moduledoc """
  A request's "Systems and data" section is called "Landscape"
  (`Alternera.Intakes.Form.sections/0`). A request type version stores the
  section of each question by name, in `intake_type_versions.fields`, so
  the stored name is rewritten: under the old one a question would be
  placed by its kind, off the Landscape tab.

  A data change only, written by hand: no resource changes. Running it
  again changes nothing. `down` leaves the rows as they are: the old name
  is no section any more, so putting it back would move the questions off
  their tab.
  """

  use Ecto.Migration

  def up do
    execute("""
    UPDATE intake_type_versions
    SET fields = ARRAY(
      SELECT CASE
               WHEN field ->> 'section' = 'Systems and data'
               THEN jsonb_set(field, '{section}', '"Landscape"')
               ELSE field
             END
      FROM unnest(fields) WITH ORDINALITY AS listed(field, position)
      ORDER BY position
    )
    WHERE EXISTS (
      SELECT 1 FROM unnest(fields) AS field WHERE field ->> 'section' = 'Systems and data'
    )
    """)
  end

  def down, do: :ok
end
