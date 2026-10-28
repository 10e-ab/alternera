defmodule AlterneraProxy.Repo.Migrations.AddCertificateFilePathToCaCertificates do
  use Ecto.Migration

  def change do
    alter table(:ca_certificates) do
      add :certificate_file_path, :text
    end

    # Migrate existing cert_pem data to filesystem paths
    # This sets the expected path - actual file writing needs separate handling
    execute(
      """
      UPDATE ca_certificates
      SET certificate_file_path = CONCAT('priv/ssl/tenants/', tenant_id::text, '/ca_certs/', id::text, '.pem')
      WHERE certificate_file_path IS NULL
      """,
      ""
    )

    # Make certificate_file_path not null after migration
    alter table(:ca_certificates) do
      modify :certificate_file_path, :text, null: false
    end
  end
end
