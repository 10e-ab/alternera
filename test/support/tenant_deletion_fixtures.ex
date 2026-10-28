defmodule AlterneraProxy.TenantDeletionFixtures do
  @moduledoc """
  Raw-row seeding for tenant-deletion tests.

  `AlterneraProxy.Accounts.TenantDeletion` counts and purges by table, so the
  tests seed one minimal row per table with plain SQL instead of walking
  each resource's create action (several need PEM material or licensing).
  Everything goes through `AlterneraProxy.Repo`, so rows stay inside the
  test's sandbox transaction.
  """

  alias AlterneraProxy.Repo

  @doc "Inserts one row into `table` for `tenant_id` with the given extra columns."
  @spec seed_row!(String.t(), String.t(), map()) :: :ok
  def seed_row!(table, tenant_id, cols \\ %{}) do
    cols = Map.put(cols, "tenant_id", Ecto.UUID.dump!(tenant_id))
    names = Map.keys(cols)
    placeholders = Enum.with_index(names, 1) |> Enum.map_join(", ", fn {_, i} -> "$#{i}" end)
    quoted = Enum.map_join(names, ", ", &~s|"#{&1}"|)
    sql = ~s|INSERT INTO "#{table}" (#{quoted}) VALUES (#{placeholders})|
    Repo.query!(sql, Enum.map(names, &Map.fetch!(cols, &1)))
    :ok
  end

  @doc "Seeds one row of the given blocker kind (everything except :members / :api_keys / :not_disabled)."
  @spec seed_blocker!(atom(), String.t()) :: :ok
  def seed_blocker!(kind, tenant_id) do
    n = System.unique_integer([:positive])
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    later = NaiveDateTime.add(now, 86_400 * 30)
    {table, cols} = blocker_row(kind, n, now, later)
    seed_row!(table, tenant_id, cols)
  end

  defp blocker_row(:environments, n, _now, _later), do: {"environments", %{"name" => "env-#{n}"}}
  defp blocker_row(:variables, n, _now, _later), do: {"variables", %{"key" => "var_#{n}"}}

  defp blocker_row(:tests, _n, now, _later),
    do: {"tests", %{"type" => "mock", "inserted_at" => now, "updated_at" => now}}

  defp blocker_row(:pipelines, n, now, _later) do
    {"pipelines",
     %{
       "id" => Ecto.UUID.dump!(Ecto.UUID.generate()),
       "name" => "pipeline-#{n}",
       "host_pattern" => "host-#{n}.example",
       "inserted_at" => now,
       "updated_at" => now
     }}
  end

  defp blocker_row(:scenarios, n, _now, _later), do: {"scenarios", %{"name" => "scenario-#{n}"}}

  defp blocker_row(:saved_searches, n, _now, _later),
    do: {"saved_searches", %{"name" => "search-#{n}", "query_structure" => %{}}}

  defp blocker_row(:auth_profiles, n, _now, _later) do
    {"auth_profiles",
     %{
       "name" => "profile-#{n}",
       "host_pattern" => "auth-#{n}.example",
       "grant_type" => "client_credentials"
     }}
  end

  defp blocker_row(:tenant_certificates, n, _now, _later),
    do: {"tenant_certificates", %{"name" => "ca-#{n}"}}

  defp blocker_row(:server_certificates, n, _now, _later) do
    {"server_certificates",
     %{
       "name" => "srv-#{n}",
       "cert_pem" => "-----BEGIN CERTIFICATE-----\n#{n}\n-----END CERTIFICATE-----",
       "key_pem_encrypted" => <<0, 1, 2>>
     }}
  end

  defp blocker_row(:upstream_ca_certificates, n, now, later) do
    {"upstream_ca_certificates",
     %{
       "name" => "upca-#{n}",
       "cert_pem" => "pem-#{n}",
       "subject" => "CN=up-#{n}",
       "issuer" => "CN=up-#{n}",
       "valid_from" => now,
       "valid_until" => later,
       "fingerprint_sha256" => "fp-upca-#{n}",
       "serial_number" => "#{n}",
       "key_type" => "rsa",
       "key_size" => 2048
     }}
  end

  defp blocker_row(:upstream_client_certificates, n, now, later) do
    {"upstream_client_certificates",
     %{
       "name" => "upcl-#{n}",
       "cert_pem" => "pem-#{n}",
       "key_pem_encrypted" => <<0, 1, 2>>,
       "host_patterns" => ["*.example"],
       "subject" => "CN=cl-#{n}",
       "fingerprint_sha256" => "fp-upcl-#{n}",
       "serial_number" => "#{n}",
       "key_type" => "rsa",
       "valid_from" => now,
       "valid_until" => later
     }}
  end

  defp blocker_row(:proxy_client_certificates, n, now, later) do
    {"proxy_client_certificates",
     %{
       "name" => "pcc-#{n}",
       "cert_pem" => "pem-#{n}",
       "fingerprint_sha256" => "fp-pcc-#{n}",
       "subject" => "CN=pcc-#{n}",
       "serial_number" => "#{n}",
       "valid_from" => now,
       "valid_until" => later
     }}
  end

  defp blocker_row(:reverse_sites, n, _now, _later) do
    {"reverse_sites",
     %{
       "name" => "site-#{n}",
       "upstream_scheme" => "http",
       "upstream_host" => "up-#{n}.example",
       "upstream_port" => 80
     }}
  end

  @doc "Counts rows in `table` for the tenant (or by `column`)."
  @spec count(String.t(), String.t(), String.t()) :: non_neg_integer()
  def count(table, tenant_id, column \\ "tenant_id") do
    %{rows: [[n]]} =
      Repo.query!(~s|SELECT count(*) FROM "#{table}" WHERE "#{column}" = $1|, [
        Ecto.UUID.dump!(tenant_id)
      ])

    n
  end

  @doc "Whether a relation with this name exists."
  @spec relation_exists?(String.t()) :: boolean()
  def relation_exists?(name) do
    %{rows: [[exists]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)", [name])

    exists
  end

  @doc "Disables a tenant and returns the updated record."
  def disable!(tenant),
    do: Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)

  @doc "Process-scoped licensing override so a super admin passes SuperAdminCheck."
  def enable_super_admin_bypass! do
    AlterneraProxy.Licensing.put_test_override(:pro, true)
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})
  end
end
