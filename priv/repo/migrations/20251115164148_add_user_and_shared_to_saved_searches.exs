defmodule AlterneraProxy.Repo.Migrations.AddUserAndSharedToSavedSearches do
  @moduledoc """
  Adds user_id and shared fields to saved_searches table to support
  both personal and shared saved searches.
  """

  use Ecto.Migration

  def up do
    alter table(:saved_searches) do
      add :user_id, :uuid
      add :shared, :boolean, null: false, default: false
    end
  end

  def down do
    alter table(:saved_searches) do
      remove :user_id
      remove :shared
    end
  end
end
