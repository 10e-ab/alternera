defmodule Alternera.TenantDeletionFixtures do
  @moduledoc """
  Raw-row seeding for tenant-deletion tests.

  `Alternera.Accounts.TenantDeletion` counts and purges by table, so the
  tests seed one minimal row per table with plain SQL instead of walking
  each resource's create action (several need PEM material or licensing).
  Everything goes through `Alternera.Repo`, so rows stay inside the
  test's sandbox transaction.
  """

  alias Alternera.Repo

  # The source's foreign keys a paper-trail table copies and requires.
  @version_columns %{
    "client_api_keys_versions" => ~w(client_id),
    "client_parts_versions" => ~w(person_id client_id),
    "external_system_endpoints_versions" => ~w(external_system_id),
    "spec_links_versions" => ~w(spec_id),
    "spec_scenarios_versions" => ~w(spec_id),
    "system_roles_versions" => ~w(person_id external_system_id)
  }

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

  @doc """
  Seeds one row in a table of `TenantDeletion.purged_tables/0`. A new
  paper-trail table needs nothing here unless it requires a column of its
  source (`@version_columns`); any other new table needs a clause of its own.
  """
  @spec seed_purged!(String.t(), String.t()) :: :ok
  def seed_purged!("scenario_executions" = table, tenant_id) do
    seed_blocker!(:scenarios, tenant_id)

    seed_row!(table, tenant_id, %{
      "execution_result" => "passed",
      "started_at" => NaiveDateTime.utc_now(),
      "scenario_id" => seeded_id("scenarios", tenant_id)
    })
  end

  def seed_purged!("reverse_site_hostnames" = table, tenant_id) do
    seed_blocker!(:reverse_sites, tenant_id)

    seed_row!(table, tenant_id, %{
      "hostname" => "h-#{System.unique_integer([:positive])}.example",
      "reverse_site_id" => seeded_id("reverse_sites", tenant_id)
    })
  end

  def seed_purged!("cleanup_stats" = table, tenant_id),
    do: seed_row!(table, tenant_id, %{"cleanup_date" => Date.utc_today()})

  def seed_purged!("pipeline_metric_snapshots" = table, tenant_id) do
    seed_row!(table, tenant_id, %{
      "pipeline_id" => Ecto.UUID.dump!(Ecto.UUID.generate()),
      "node" => "test@127.0.0.1",
      "snapshot_at" => DateTime.utc_now()
    })
  end

  def seed_purged!("alert_call_minutes" = table, tenant_id) do
    seed_row!(table, tenant_id, %{
      "minute" => NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second),
      "node" => "test@127.0.0.1"
    })
  end

  def seed_purged!(table, tenant_id) do
    if not String.ends_with?(table, "_versions"),
      do: raise(ArgumentError, "add a seed_purged!/2 clause for #{table}")

    cols =
      for column <- ["version_source_id" | Map.get(@version_columns, table, [])],
          into: %{"version_action_type" => "create", "version_action_name" => "create"},
          do: {column, Ecto.UUID.dump!(Ecto.UUID.generate())}

    seed_row!(table, tenant_id, cols)
  end

  defp seeded_id(table, tenant_id) do
    %{rows: [[id] | _]} =
      Repo.query!(~s|SELECT id FROM "#{table}" WHERE tenant_id = $1|, [
        Ecto.UUID.dump!(tenant_id)
      ])

    id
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
    Alternera.Licensing.put_test_override(:pro, true)
    Alternera.Licensing.put_test_override(:features, %{super_admin_bypass: true})
  end
end
