defmodule AlterneraProxy.Repo.Migrations.MakeCertPemNullable do
  use Ecto.Migration

  def change do
    # cert_pem is no longer used - certificates are now stored on filesystem
    # Make it nullable for backwards compatibility
    alter table(:ca_certificates) do
      modify :cert_pem, :text, null: true
      modify :description, :text, null: true
    end
  end
end
