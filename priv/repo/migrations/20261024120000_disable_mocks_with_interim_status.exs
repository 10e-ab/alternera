defmodule AlterneraProxy.Repo.Migrations.DisableMocksWithInterimStatus do
  @moduledoc """
  Disables every enabled mock whose `status_code` is outside 200..599, the
  range `AlterneraProxy.Testing.Validations.StatusCode` now holds a mock to.

  Such a mock was served as if its status were final: a 1xx (typically a
  recorded WebSocket handshake's 101) left the client waiting for a response
  that never came. The row is kept, so its owner can change the status and
  enable it again; the validation refuses enabling it before then. Each
  disabled test id is logged. Spies and probes do not serve the status and
  are left alone.

  `down` does nothing: which rows were enabled before is not recorded.

  Written by hand: a data migration, no schema change.
  """

  use Ecto.Migration

  require Logger

  def up, do: disable(repo())

  def down, do: :ok

  @doc """
  Disables the mocks and logs each one. Public so a test can run it against
  the sandboxed repo. Returns the number disabled.
  """
  def disable(repo) do
    %{rows: rows} =
      repo.query!("""
      UPDATE tests SET enabled = false, updated_at = now()
      WHERE type = 'mock' AND enabled AND (status_code < 200 OR status_code > 599)
      RETURNING id, status_code
      """)

    Enum.each(rows, fn [id, status] ->
      Logger.warning(
        "DisableMocksWithInterimStatus: disabled mock #{Ecto.UUID.cast!(id)} " <>
          "answering #{status}, not a final status (200..599)"
      )
    end)

    length(rows)
  end
end
