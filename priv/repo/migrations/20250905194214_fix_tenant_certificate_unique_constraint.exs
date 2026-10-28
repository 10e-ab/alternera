defmodule AlterneraProxy.Repo.Migrations.FixTenantCertificateUniqueConstraint do
  use Ecto.Migration

  def up do
    # Drop the old index that prevents multiple inactive certificates
    drop_if_exists unique_index(:tenant_certificates, [:tenant_id, :active],
                     name: "tenant_certificates_unique_active_per_tenant_index"
                   )

    # Create a partial unique index that only applies when active = true
    # This allows multiple inactive certificates per tenant, but only one active certificate
    create unique_index(:tenant_certificates, [:tenant_id],
             where: "active = true",
             name: "tenant_certificates_unique_active_per_tenant_index"
           )
  end

  def down do
    # Drop the partial unique index
    drop_if_exists unique_index(:tenant_certificates, [:tenant_id],
                     where: "active = true",
                     name: "tenant_certificates_unique_active_per_tenant_index"
                   )

    # Restore the original index (this will prevent rollback if there are multiple inactive certs)
    create unique_index(:tenant_certificates, [:tenant_id, :active],
             name: "tenant_certificates_unique_active_per_tenant_index"
           )
  end
end
