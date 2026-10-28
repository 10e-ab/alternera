defmodule AlterneraProxy.Repo.Migrations.RestrictHostPatternsTest do
  @moduledoc """
  The data migration that rewrites every stored host into the restricted
  Host field (`priv/repo/migrations/20261018100000_restrict_host_patterns.exs`):
  a port becomes a Port condition, a regex spelling one host becomes that
  host, a `host` condition moves into the field; a row it cannot rewrite
  keeps what it had, is disabled and gets a notification. The writes the
  restriction refuses are covered here too: a host it does not accept, a
  `host` condition, and enabling a row whose stored host is still the old
  form.

  Hosts and conditions are written with raw SQL, as the migration found
  them.
  """
  # async: false — the migration reads every row of `pipelines` and `tests`.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.Test

  Code.require_file("priv/repo/migrations/20261018100000_restrict_host_patterns.exs")
  @migration AlterneraProxy.Repo.Migrations.RestrictHostPatterns

  @port443 %{"type" => "port", "operator" => "equals", "value" => 443}

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp stored_pipeline(tenant, host_pattern, conditions) do
    pipeline =
      insert_pipeline(%{tenant_id: tenant.id, host_pattern: "placeholder.test", conditions: []})

    Repo.query!("UPDATE pipelines SET host_pattern = $1, conditions = $2 WHERE id = $3", [
      host_pattern,
      conditions,
      Ecto.UUID.dump!(pipeline.id)
    ])

    pipeline.id
  end

  defp stored_test(tenant, host_pattern, conditions) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "restrict #{System.unique_integer([:positive])}",
          type: :mock,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    Repo.query!("UPDATE tests SET host_pattern = $1, conditions = $2 WHERE id = $3", [
      host_pattern,
      conditions,
      Ecto.UUID.dump!(test.id)
    ])

    test.id
  end

  defp row(table, id) do
    %{rows: [[host, conditions, enabled]]} =
      Repo.query!("SELECT host_pattern, conditions, enabled FROM #{table} WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])

    {host, conditions, enabled}
  end

  defp notification(id) do
    Repo.query!("SELECT title, link FROM notifications WHERE reference_id LIKE $1", [
      "host_pattern_restriction:%:#{id}"
    ]).rows
  end

  test "a port becomes a Port condition and a literal regex its host", %{tenant: tenant} do
    port = stored_pipeline(tenant, "mule.local:443", [])
    regex = stored_pipeline(tenant, "^hello\\.com$", [])

    current =
      stored_pipeline(tenant, "api.example.com", [%{"type" => "method", "value" => "GET"}])

    @migration.restrict(Repo)

    assert row("pipelines", port) == {"mule.local", [@port443], true}
    assert row("pipelines", regex) == {"hello.com", [], true}

    assert row("pipelines", current) ==
             {"api.example.com", [%{"type" => "method", "value" => "GET"}], true}
  end

  test "any host is * on a pipeline and nil on a test", %{tenant: tenant} do
    pipeline = stored_pipeline(tenant, "^.*$", [])
    test = stored_test(tenant, ".*", %{})

    @migration.restrict(Repo)

    assert {"*", [], true} = row("pipelines", pipeline)
    assert {nil, %{}, true} = row("tests", test)
  end

  test "a host condition moves into a test's Host field", %{tenant: tenant} do
    id =
      stored_test(tenant, nil, %{
        "0" => %{"type" => "host", "operator" => "equals", "value" => "api.example.com"},
        "1" => %{"type" => "method", "value" => "GET"}
      })

    @migration.restrict(Repo)

    assert row("tests", id) ==
             {"api.example.com", %{"1" => %{"type" => "method", "value" => "GET"}}, true}
  end

  test "what cannot be rewritten is kept, disabled and notified", %{tenant: tenant} do
    glob = stored_pipeline(tenant, "api-*.example.com", [])

    contains =
      stored_test(tenant, nil, %{
        "0" => %{"type" => "host", "operator" => "contains", "value" => "staging"}
      })

    @migration.restrict(Repo)

    assert row("pipelines", glob) == {"api-*.example.com", [], false}
    assert [[title, "/pipelines/" <> _]] = notification(glob)
    assert title =~ "disabled"

    assert {nil, %{"0" => %{"type" => "host"}}, false} = row("tests", contains)
    assert [[_title, "/tests/" <> _]] = notification(contains)
  end

  describe "writes" do
    test "a host the field does not take is refused, naming the way out", %{tenant: tenant} do
      assert {:error, error} =
               Pipeline
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   tenant_id: tenant.id,
                   name: "with port",
                   host_pattern: "api.example.com:8443",
                   priority: 100
                 },
                 authorize?: false,
                 tenant: tenant.id
               )
               |> Ash.create(tenant: tenant.id)

      assert Exception.message(error) =~ "Port condition"
    end

    test "a host condition is refused", %{tenant: tenant} do
      assert {:error, error} =
               Pipeline
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   tenant_id: tenant.id,
                   name: "host condition",
                   host_pattern: "*",
                   priority: 100,
                   conditions: [%{"type" => "host", "operator" => "equals", "value" => "a.com"}]
                 },
                 authorize?: false,
                 tenant: tenant.id
               )
               |> Ash.create(tenant: tenant.id)

      assert Exception.message(error) =~ "host conditions are no longer supported"
    end

    test "a disabled row with an old host can be renamed but not enabled", %{tenant: tenant} do
      id = stored_pipeline(tenant, "api-*.example.com", [])
      Repo.query!("UPDATE pipelines SET enabled = false WHERE id = $1", [Ecto.UUID.dump!(id)])
      pipeline = Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)

      assert {:ok, _renamed} =
               pipeline
               |> Ash.Changeset.for_update(:update, %{name: "renamed"},
                 authorize?: false,
                 tenant: tenant.id
               )
               |> Ash.update(tenant: tenant.id)

      assert {:error, error} =
               pipeline
               |> Ash.Changeset.for_update(:update, %{enabled: true},
                 authorize?: false,
                 tenant: tenant.id
               )
               |> Ash.update(tenant: tenant.id)

      assert Exception.message(error) =~ "globs and regular expressions are not supported"
    end
  end
end
