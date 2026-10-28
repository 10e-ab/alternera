defmodule AlterneraProxy.Repo.Migrations.BackfillHostlessTestHostsTest do
  @moduledoc """
  The data migration that gives a host to tests without one whose
  conditions name one
  (`priv/repo/migrations/20261010090000_backfill_hostless_test_hosts.exs`):
  only `NULL` rows are written, a URL's non-default port is kept, a test
  whose conditions name no host stays any host, and the filled value is
  what the host index already used.
  """
  # async: false — the backfill reads every row of `tests`.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.{Test, TestHost}

  Code.require_file("priv/repo/migrations/20261010090000_backfill_hostless_test_hosts.exs")
  @migration AlterneraProxy.Repo.Migrations.BackfillHostlessTestHosts

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp test_with(tenant, conditions, host_pattern) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "hostless #{System.unique_integer([:positive])}",
          type: :mock,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    Repo.query!("UPDATE tests SET conditions = $1, host_pattern = $2 WHERE id = $3", [
      conditions,
      host_pattern,
      Ecto.UUID.dump!(test.id)
    ])

    test.id
  end

  defp host_pattern(id) do
    %{rows: [[pattern]]} =
      Repo.query!("SELECT host_pattern FROM tests WHERE id = $1", [Ecto.UUID.dump!(id)])

    pattern
  end

  defp url(pattern),
    do: %{
      "0" => %{"type" => "method", "value" => "GET"},
      "1" => %{"type" => "url", "operator" => "equals_without_query", "pattern" => pattern}
    }

  test "fills hostless tests from their URL condition, keeping a non-default port", ctx do
    plain = test_with(ctx.tenant, url("https://httpbin.org/xml"), nil)
    default_port = test_with(ctx.tenant, url("https://API.example.com:443/x"), nil)
    ported = test_with(ctx.tenant, url("http://localhost:8082/x"), nil)
    no_host = test_with(ctx.tenant, %{"0" => %{"type" => "method", "value" => "GET"}}, nil)
    set = test_with(ctx.tenant, url("https://httpbin.org/xml"), "*.example.org")

    @migration.backfill(Repo)

    assert host_pattern(plain) == "httpbin.org"
    assert host_pattern(default_port) == "api.example.com"
    assert host_pattern(ported) == "localhost:8082"
    assert host_pattern(no_host) == nil
    # A host already set is never touched.
    assert host_pattern(set) == "*.example.org"

    # Running it again changes nothing.
    @migration.backfill(Repo)
    assert host_pattern(ported) == "localhost:8082"
  end

  test "the filled host is the one the host index already used" do
    conditions = url("http://localhost:8082/x")

    assert TestHost.index_pattern(%{host_pattern: nil, conditions: conditions}) ==
             "localhost:8082"
  end

  test "down leaves the column alone", ctx do
    id = test_with(ctx.tenant, url("https://httpbin.org/xml"), nil)
    @migration.backfill(Repo)

    assert @migration.down() == :ok
    assert host_pattern(id) == "httpbin.org"
  end
end
