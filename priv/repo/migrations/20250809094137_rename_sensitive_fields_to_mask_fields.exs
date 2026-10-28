defmodule AlterneraProxy.Repo.Migrations.RenameSensitiveFieldsToMaskFields do
  use Ecto.Migration

  def change do
    rename table(:settings), :sensitive_headers, to: :mask_headers
    rename table(:settings), :sensitive_query_params, to: :mask_query_params
    rename table(:settings), :sensitive_body_patterns, to: :mask_body_patterns
  end
end
