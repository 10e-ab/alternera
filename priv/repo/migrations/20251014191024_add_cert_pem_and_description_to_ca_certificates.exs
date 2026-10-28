defmodule AlterneraProxy.Repo.Migrations.AddCertPemAndDescriptionToCaCertificates do
  use Ecto.Migration

  def change do
    alter table(:ca_certificates) do
      add :cert_pem, :text
      add :description, :text
    end

    # Migrate data from certificate_file_path to cert_pem if needed
    execute(
      """
      UPDATE ca_certificates
      SET cert_pem = certificate_file_path
      WHERE cert_pem IS NULL AND certificate_file_path IS NOT NULL
      """,
      ""
    )

    # Now make cert_pem NOT NULL after migrating data
    alter table(:ca_certificates) do
      modify :cert_pem, :text, null: false
    end

    # Remove the old column
    alter table(:ca_certificates) do
      remove :certificate_file_path
    end
  end
end
