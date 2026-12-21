defmodule Alternera.ExportImport.TenantResourcesImportTest do
  @moduledoc """
  A tenant's environments, variables, reverse sites and clients travel
  in an archive (format version 18), by name: an import creates them in
  another tenant, leaves them Unchanged on a second run, skips them under
  Create only, takes secret values from `:secrets` (never from the file),
  and finds the clients and sites the file brings for the pipelines
  and clients that name them.
  """
  use Alternera.DataCase, async: true

  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.ExportImport.{Archive, Importer, TenantResources}
  alias Alternera.Proxy.ReverseSite
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Variable

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    staging =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "staging", color: "#22C55E"},
        tenant: source.id
      )
      |> Ash.create!(authorize?: false)

    variable!(source, %{key: "BASE_URL", value: "https://a.test", is_global: true})
    variable!(source, %{key: "TOKEN", value: "s3cret", is_global: true, is_secret: true})

    variable!(source, %{
      key: "BASE_URL",
      value: "https://staging.a.test",
      environment_id: staging.id
    })

    site =
      ReverseProxyTestHelpers.create_reverse_site!(source,
        name: "shop",
        hostnames: ["shop-#{System.unique_integer([:positive])}.example.test"],
        upstream_port: 8443
      )

    TestHelpers.create_client(source, %{
      display_name: "billing",
      auth_methods: [:api_key],
      groups: ["finance"],
      reverse_site_ids: [site.id]
    })

    %{source: source, target: target}
  end

  defp variable!(tenant, attrs) do
    Variable
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant.id)
    |> Ash.create!(authorize?: false)
  end

  # A hostname is claimed install-wide, so the source's site moves to a
  # fresh one once exported: the target can then claim the exported names.
  defp export!(tenant) do
    {:ok, resources} = TenantResources.export(tenant.id)
    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: resources)

    for site <- read_all(ReverseSite, tenant) do
      site
      |> Ash.Changeset.for_update(
        :update,
        %{hostnames: ["moved-#{System.unique_integer([:positive])}.example.test"]},
        tenant: tenant.id
      )
      |> Ash.update!(authorize?: false)
    end

    zip
  end

  # An environment list leaves out the tenant's built-in Saved one, which
  # every tenant has.
  defp read_all(resource, tenant, opts \\ []) do
    resource
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(Keyword.merge([tenant: tenant.id, authorize?: false], opts))
    |> Enum.reject(&Map.get(&1, :builtin, false))
  end

  # The exported environments but the built-in Saved one.
  defp named(docs), do: Enum.reject(docs, &(&1["name"] == "Saved"))

  test "the export names references and carries no secret value", %{source: source} do
    {:ok, docs} = TenantResources.export(source.id)

    assert [
             %{"name" => "Saved", "position" => 1, "builtin" => true},
             %{"name" => "staging", "color" => "#22C55E"} = staging
           ] = docs.environments

    refute Map.has_key?(staging, "builtin")
    token = Enum.find(docs.tenant_variables, &(&1["key"] == "TOKEN"))
    assert token["secret"] == true
    refute Map.has_key?(token, "value")
    assert Enum.any?(docs.tenant_variables, &(&1["environment"] == "staging"))
    assert [%{"name" => "shop", "upstream_port" => 8443}] = docs.reverse_sites
    assert [%{"display_name" => "billing", "reverse_sites" => ["shop"]}] = docs.clients
  end

  test "an import creates everything by name, with secrets supplied", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.environments.create == 1
    assert preview.summary.tenant_variables.create == 2
    assert preview.summary.reverse_sites.create == 1
    assert preview.summary.clients.create == 1

    assert [%{name: "TOKEN", stored: false, supplied: false}] = preview.secrets
    assert Enum.any?(preview.warnings, &(&1 =~ "TOKEN is a secret"))

    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, :create_only, secrets: %{"TOKEN" => "fresh"})

    assert results.environments.created == 1
    assert results.tenant_variables.created == 3, inspect(results.tenant_variables)
    assert results.reverse_sites.created == 1, inspect(results.reverse_sites)
    assert results.clients.created == 1, inspect(results.clients)

    [env] = read_all(Environment, ctx.target)
    vars = read_all(Variable, ctx.target)
    assert Enum.any?(vars, &(&1.key == "BASE_URL" and &1.environment_id == env.id))
    token = Enum.find(vars, &(&1.key == "TOKEN"))
    assert token.is_secret
    assert Alternera.Vault.decrypt!(token.encrypted_value) == "fresh"

    [site] = read_all(ReverseSite, ctx.target)
    [user] = read_all(Client, ctx.target)
    assert user.display_name == "billing"
    assert user.groups == ["finance"]
    assert user.reverse_site_ids == [site.id]
  end

  test "new environments arrive in the file's order, after the target's own", ctx do
    env! = fn tenant, name ->
      Environment
      |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id)
      |> Ash.create!(authorize?: false)
    end

    alpha = env!.(ctx.source, "alpha")
    zeta = env!.(ctx.source, "zeta")
    staging = Enum.find(read_all(Environment, ctx.source), &(&1.name == "staging"))

    {:ok, saved} = Environment.saved(ctx.source.id)

    {:ok, _} =
      Environment.reorder([saved.id, zeta.id, staging.id, alpha.id],
        tenant: ctx.source.id,
        authorize?: false
      )

    env!.(ctx.target, "local")

    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert docs.environments |> Enum.map(&{&1["name"], &1["position"]}) |> Enum.sort() ==
             [{"Saved", 1}, {"alpha", 4}, {"staging", 3}, {"zeta", 2}]

    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        secrets: %{"TOKEN" => "x"}
      )

    assert results.environments.created == 3

    assert Environment.by_tenant!(ctx.target.id, tenant: ctx.target.id, authorize?: false)
           |> Enum.map(&{&1.name, &1.position}) ==
             [{"Saved", 1}, {"local", 2}, {"zeta", 3}, {"staging", 4}, {"alpha", 5}]

    # A second import finds them Unchanged, Saved too: a position is never
    # compared.
    {:ok, again} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert again.environments.unchanged == 4
  end

  test "a second import is Unchanged, and Create only skips", ctx do
    zip = export!(ctx.source)

    {:ok, _} =
      Importer.apply_import(zip, ctx.target.id, :create_only, secrets: %{"TOKEN" => "x"})

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    # Saved and staging.
    assert again.environments.unchanged == 2
    assert again.tenant_variables.unchanged == 3, inspect(again.tenant_variables)
    assert again.reverse_sites.unchanged == 1, inspect(again.reverse_sites)
    assert again.clients.unchanged == 1, inspect(again.clients)

    {:ok, skipped} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert skipped.reverse_sites.skipped == 1
  end

  test "a new secret without a value is left out and counted failed", ctx do
    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    assert results.tenant_variables.created == 2
    assert results.tenant_variables.failed == 1
    assert [line] = results.tenant_variables.errors
    assert line =~ "TOKEN"
  end

  test "an update changes a site's settings", ctx do
    zip = export!(ctx.source)

    {:ok, _} =
      Importer.apply_import(zip, ctx.target.id, :create_only, secrets: %{"TOKEN" => "x"})

    [site] = read_all(ReverseSite, ctx.source)

    site
    |> Ash.Changeset.for_update(:update, %{upstream_port: 9443}, tenant: ctx.source.id)
    |> Ash.update!(authorize?: false)

    zip = export!(ctx.source)
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)

    assert %{action: :update, diff: %{"upstream_port" => %{from: 8443, to: 9443}}} =
             Enum.find(preview.changes, &(&1.resource_type == "reverse_site"))

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
    assert [%{upstream_port: 9443}] = read_all(ReverseSite, ctx.target)
  end

  test "an environment's settings and source travel, and an update changes them", ctx do
    [staging] = read_all(Environment, ctx.source)

    staging
    |> Ash.Changeset.for_update(
      :update,
      %{settings: %{"error_detail" => "full"}, source: :saves},
      tenant: ctx.source.id
    )
    |> Ash.update!(authorize?: false)

    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert [%{"settings" => %{"error_detail" => "full"}, "source" => "saves"}] =
             named(docs.environments)

    {:ok, _} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        secrets: %{"TOKEN" => "x"}
      )

    assert [%{settings: %{"error_detail" => "full"}, source: :saves}] =
             read_all(Environment, ctx.target)

    staging
    |> Ash.Changeset.for_update(:update, %{settings: %{"timeout_ms" => 60_000}},
      tenant: ctx.source.id
    )
    |> Ash.update!(authorize?: false)

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert results.environments.updated == 1, inspect(results.environments)
    assert [%{settings: %{"timeout_ms" => 60_000}}] = read_all(Environment, ctx.target)
  end

  test "an environment's branch travels; where it runs and arrival stay behind", ctx do
    [staging] = read_all(Environment, ctx.source)

    staging
    |> Ash.Changeset.for_update(
      :update,
      %{git_branch: "release/staging", location: :remote, activate_on_arrival: true},
      tenant: ctx.source.id
    )
    |> Ash.update!(authorize?: false)

    {:ok, docs} = TenantResources.export(ctx.source.id)
    assert [%{"git_branch" => "release/staging"} = doc] = named(docs.environments)
    refute Map.has_key?(doc, "location")
    refute Map.has_key?(doc, "activate_on_arrival")

    {:ok, _} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        secrets: %{"TOKEN" => "x"}
      )

    assert [%{git_branch: "release/staging", location: :local, activate_on_arrival: false}] =
             read_all(Environment, ctx.target)
  end

  test "the built-in Saved matches the target's whatever its name", ctx do
    {:ok, saved} = Environment.saved(ctx.source.id)

    saved
    |> Ash.Changeset.for_update(:update, %{name: "Saved (built-in)"}, tenant: ctx.source.id)
    |> Ash.update!(authorize?: false)

    # An ordinary environment that took the name the built-in one had.
    other =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Saved", source: :releases},
        tenant: ctx.source.id
      )
      |> Ash.create!(authorize?: false)

    variable!(ctx.source, %{key: "REGION", value: "eu", environment_id: other.id})

    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing,
        secrets: %{"TOKEN" => "x"}
      )

    assert results.environments.failed == 0, inspect(results.environments)
    {:ok, target_saved} = Environment.saved(ctx.target.id)
    assert target_saved.name == "Saved (built-in)"

    assert %{source: :releases, builtin: false} =
             ordinary = Enum.find(read_all(Environment, ctx.target), &(&1.name == "Saved"))

    assert [%{key: "REGION"}] =
             read_all(Variable, ctx.target) |> Enum.filter(&(&1.environment_id == ordinary.id))
  end

  test "an environment that would take the built-in one's name is refused", ctx do
    docs = %{environments: [%{"name" => "Saved", "source" => "releases"}]}

    {_summary, _changes, errors, _warnings, _secrets} =
      TenantResources.preview(docs, ctx.target.id, :update_existing)

    assert Enum.any?(errors, &(&1 =~ "the built-in Saved environment here has that name")),
           inspect(errors)
  end

  test "settings written another way import Unchanged the second time", ctx do
    {:ok, resources} = TenantResources.export(ctx.source.id)

    resources =
      Map.update!(resources, :environments, fn [saved, doc] ->
        [
          saved,
          Map.put(doc, "settings", %{"timeout_ms" => "60000", "retry_policy" => "safe_methods"})
        ]
      end)

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: resources)

    {:ok, _} =
      Importer.apply_import(zip, ctx.target.id, :create_only, secrets: %{"TOKEN" => "x"})

    assert [%{settings: %{"timeout_ms" => 60_000, "retry_policy" => "safe"}}] =
             read_all(Environment, ctx.target)

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    # Saved and staging.
    assert again.environments.unchanged == 2, inspect(again.environments)
  end

  test "an include toggle leaves a group out", ctx do
    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        include_clients: false,
        include_variables: false
      )

    assert results.clients.created == 0
    assert results.tenant_variables.created == 0
    assert results.reverse_sites.created == 1
    assert read_all(Client, ctx.target) == []
  end

  test "an update sets a site back to the tenant's key exchange setting", ctx do
    zip = export!(ctx.source)

    {:ok, _} =
      Importer.apply_import(zip, ctx.target.id, :create_only, secrets: %{"TOKEN" => "x"})

    [site] = read_all(ReverseSite, ctx.target)

    site
    |> Ash.Changeset.for_update(
      :update,
      %{key_exchange_client: :require, key_exchange_client_report_only: false},
      tenant: ctx.target.id
    )
    |> Ash.update!(authorize?: false)

    # The source's site follows the tenant: its file says tenant.
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)

    assert [%{key_exchange_client: nil, key_exchange_client_report_only: true}] =
             read_all(ReverseSite, ctx.target)
  end

  test "an import refuses a key exchange setting a site cannot have", ctx do
    for value <- ["classical_only", "post_quantum_please"] do
      docs = %{
        reverse_sites: [
          %{
            "name" => "kx-#{value}",
            "hostnames" => ["kx-#{System.unique_integer([:positive])}.example.test"],
            "upstream_host" => "upstream.example.test",
            "key_exchange_client" => value
          }
        ]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)
      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)

      assert results.reverse_sites.created == 0 and results.reverse_sites.failed == 1,
             "#{value}: #{inspect(results.reverse_sites)}"
    end

    refute Enum.any?(read_all(ReverseSite, ctx.target), &(&1.name =~ "kx-"))
  end

  test "a short document keeps what it leaves out, and is no change applied twice", ctx do
    hostname = "short-#{System.unique_integer([:positive])}.example.test"

    docs = %{
      environments: [%{"name" => "staging"}],
      tenant_variables: [
        %{"key" => "TOKEN", "global" => true, "secret" => true},
        %{"key" => "BASE_URL", "environment" => "staging", "global" => false, "value" => "x"}
      ],
      reverse_sites: [
        %{
          "name" => "shop",
          "hostnames" => [hostname],
          "upstream_host" => "upstream-b.example.test"
        }
      ],
      clients: [%{"display_name" => "billing", "groups" => ["finance", "ops"]}]
    }

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    secrets = %{"TOKEN" => "s3cret"}

    {:ok, results} =
      Importer.apply_import(zip, ctx.source.id, :update_existing, secrets: secrets)

    assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
    assert results.clients.updated == 1, inspect(results.clients)
    # The stored secret was supplied again: no change.
    assert results.tenant_variables.unchanged == 1

    [env] = read_all(Environment, ctx.source)
    assert env.color == "#22C55E"
    [site] = read_all(ReverseSite, ctx.source)
    assert site.upstream_host == "upstream-b.example.test" and site.upstream_port == 8443
    [user] = read_all(Alternera.Accounts.Client, ctx.source, load: [:reverse_site_ids])
    assert user.groups == ["finance", "ops"]
    assert user.reverse_site_ids == [site.id]

    {:ok, again} = Importer.validate(zip, ctx.source.id, mode: :update_existing, secrets: secrets)
    assert again.valid, inspect(again.errors)

    for group <- [:environments, :tenant_variables, :reverse_sites, :clients] do
      assert again.summary[group].create == 0 and again.summary[group].update == 0,
             "#{group}: #{inspect(again.summary[group])}"
    end
  end

  test "the preview refuses a site whose hostname another tenant claims", ctx do
    {:ok, resources} = TenantResources.export(ctx.source.id)
    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: resources)
    [%{"hostnames" => [hostname]}] = resources.reverse_sites

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)

    refute preview.valid
    assert "reverse_site shop: hostname #{hostname} is already in use" in preview.errors

    # Its own tenant re-importing it is no clash.
    {:ok, again} = Importer.validate(zip, ctx.source.id, mode: :update_existing)
    assert again.valid, inspect(again.errors)
  end

  test "a hostname one site gives up another site of the file takes", ctx do
    [shop] = read_all(ReverseSite, ctx.source, load: [:hostnames])
    [held] = shop.hostnames
    fresh = "fresh-#{System.unique_integer([:positive])}.example.test"

    # `cart` comes first in the file, though `shop` must give the name up first.
    docs = %{
      reverse_sites: [
        %{"name" => "cart", "hostnames" => [held]},
        %{"name" => "shop", "hostnames" => [fresh]}
      ]
    }

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

    {:ok, preview} = Importer.validate(zip, ctx.source.id, mode: :update_existing)
    assert preview.valid, inspect(preview.errors)

    {:ok, results} = Importer.apply_import(zip, ctx.source.id, :update_existing)
    assert results.reverse_sites.created == 1, inspect(results.reverse_sites)
    assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)

    sites = read_all(ReverseSite, ctx.source, load: [:hostnames])
    assert %{hostnames: [^held]} = Enum.find(sites, &(&1.name == "cart"))
    assert %{hostnames: [^fresh]} = Enum.find(sites, &(&1.name == "shop"))
  end

  test "a secret made plain needs a value", ctx do
    docs = %{tenant_variables: [%{"key" => "TOKEN", "global" => true, "secret" => false}]}
    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

    {:ok, preview} = Importer.validate(zip, ctx.source.id, mode: :update_existing)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "give a value to make it a plain variable"))

    token = Enum.find(read_all(Variable, ctx.source), &(&1.key == "TOKEN"))
    assert token.is_secret

    # Leaving `secret` out keeps it a secret.
    docs = %{tenant_variables: [%{"key" => "TOKEN", "global" => true}]}
    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, results} = Importer.apply_import(zip, ctx.source.id, :update_existing)
    assert results.tenant_variables.unchanged == 1, inspect(results.tenant_variables)
  end

  test "two sites swapping hostnames are refused in the preview", ctx do
    [shop] = read_all(ReverseSite, ctx.source, load: [:hostnames])
    [shop_name] = shop.hostnames
    cart_name = "cart-#{System.unique_integer([:positive])}.example.test"

    ReverseProxyTestHelpers.create_reverse_site!(ctx.source,
      name: "cart",
      hostnames: [cart_name],
      upstream_port: 8444
    )

    docs = %{
      reverse_sites: [
        %{"name" => "shop", "hostnames" => [cart_name]},
        %{"name" => "cart", "hostnames" => [shop_name]}
      ]
    }

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, preview} = Importer.validate(zip, ctx.source.id, mode: :update_existing)

    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "move round a cycle"))
  end

  # A supplied secret is compared with the stored one, and the clients a
  # preview shows are read without policies: neither answers to a role
  # that may not write variables or read clients.
  describe "an actor below test admin" do
    setup ctx do
      viewer = TestHelpers.create_user(%{})
      TestHelpers.create_membership(viewer, ctx.source, "log_viewer")
      %{viewer: TestHelpers.with_api_key(viewer, :log_viewer)}
    end

    test "learns nothing from a supplied secret", ctx do
      docs = %{tenant_variables: [%{"key" => "TOKEN", "global" => true, "secret" => true}]}
      {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

      answer = fn guess ->
        {:ok, results} =
          Importer.apply_import(zip, ctx.source.id, :update_existing,
            secrets: %{"TOKEN" => guess},
            actor: ctx.viewer
          )

        Map.take(results.tenant_variables, [:created, :updated, :unchanged, :failed])
      end

      assert answer.("s3cret") == answer.("wrong guess")
    end

    test "is shown no client in a preview", ctx do
      docs = %{clients: [%{"display_name" => "billing", "groups" => ["other"]}]}
      {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

      {:ok, preview} =
        Importer.validate(zip, ctx.source.id, mode: :update_existing, actor: ctx.viewer)

      refute Enum.any?(preview.changes, &(&1[:group] == :clients or &1[:type] == "client"))
      refute inspect(preview.changes) =~ "finance"
      assert Enum.any?(preview.warnings, &(&1 =~ "clients are left out"))

      {:ok, admin_view} = Importer.validate(zip, ctx.source.id, mode: :update_existing)
      assert inspect(admin_view.changes) =~ "finance"
    end
  end
end
