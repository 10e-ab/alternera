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

  describe "what a record no longer has" do
    setup ctx do
      {:ok, _} =
        Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
          secrets: %{"TOKEN" => "x"}
        )

      :ok
    end

    test "an export states every field, null and empty included", ctx do
      {:ok, docs} = TenantResources.export(ctx.source.id)
      [site] = docs.reverse_sites

      # A server certificate never travels: absent when the site has none.
      refute Map.has_key?(site, "server_certificate")

      assert %{
               "default_usage_plan" => nil,
               "anonymous_usage_plan" => nil,
               "environment" => nil,
               "trusted_issuers" => [],
               "client_ca_pem" => nil
             } = site

      [client] = docs.clients
      assert %{"usage_plan" => nil, "environment" => nil} = client
      for field <- ~w(groups allowed_networks reverse_sites), do: assert(is_list(client[field]))

      # Absent, not null: a secret's value, a global variable's environment,
      # `builtin` on an ordinary environment.
      token = Enum.find(docs.tenant_variables, &(&1["key"] == "TOKEN"))
      refute Map.has_key?(token, "value")
      refute Map.has_key?(token, "environment")
      assert Map.has_key?(token, "description")
      refute docs.environments |> Enum.find(&(&1["name"] == "staging")) |> Map.has_key?("builtin")
    end

    test "a client's emptied groups and sites, and a site's removed plan, are so here too", ctx do
      plan = usage_plan!(ctx.source, "gold")
      usage_plan!(ctx.target, "gold")
      [site] = read_all(ReverseSite, ctx.source)
      [client] = read_all(Client, ctx.source)

      update!(site, ctx.source, %{default_usage_plan_id: plan.id})
      update!(client, ctx.source, %{usage_plan_id: plan.id})

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
      assert results.clients.updated == 1, inspect(results.clients)
      assert [%{default_usage_plan_id: plan_here}] = read_all(ReverseSite, ctx.target)
      assert is_binary(plan_here)
      assert [%{usage_plan_id: ^plan_here, groups: ["finance"]}] = read_all(Client, ctx.target)

      [site] = read_all(ReverseSite, ctx.source)
      [client] = read_all(Client, ctx.source)
      update!(site, ctx.source, %{default_usage_plan_id: nil})
      update!(client, ctx.source, %{usage_plan_id: nil, groups: [], reverse_site_ids: []})

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
      assert results.clients.updated == 1, inspect(results.clients)

      assert [%{default_usage_plan_id: nil}] = read_all(ReverseSite, ctx.target)

      assert [%{usage_plan_id: nil, groups: [], reverse_site_ids: []}] =
               read_all(Client, ctx.target, load: [:reverse_site_ids])
    end

    test "a stated null clears a site's field, and is no change applied twice", ctx do
      [site] = read_all(ReverseSite, ctx.target)
      update!(site, ctx.target, %{api_key_header: "x-api-key"})

      docs = %{reverse_sites: [%{"name" => "shop", "api_key_header" => nil}]}
      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
      assert [%{api_key_header: nil, upstream_port: 8443}] = read_all(ReverseSite, ctx.target)

      {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert again.reverse_sites.unchanged == 1, inspect(again.reverse_sites)
    end

    test "a name the target has not got leaves what the record has here", ctx do
      plan = usage_plan!(ctx.target, "local plan")
      [site] = read_all(ReverseSite, ctx.target)
      [client] = read_all(Client, ctx.target)
      {certificate, _fixture} = ReverseProxyTestHelpers.create_server_certificate!(ctx.target)

      update!(site, ctx.target, %{
        default_usage_plan_id: plan.id,
        server_certificate_id: certificate.id
      })

      update!(client, ctx.target, %{usage_plan_id: plan.id})

      docs = %{
        reverse_sites: [
          %{
            "name" => "shop",
            "default_usage_plan" => "plan of elsewhere",
            "server_certificate" => "certificate of elsewhere",
            "trusted_issuers" => ["issuer of elsewhere"]
          }
        ],
        clients: [
          %{
            "display_name" => "billing",
            "usage_plan" => "plan of elsewhere",
            "reverse_sites" => ["shop", "site of elsewhere"]
          }
        ]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)

      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
      assert preview.valid, inspect(preview.errors)
      assert preview.summary.reverse_sites.update == 0
      assert preview.summary.clients.update == 0

      for warning <- [
            "reverse_site shop: its usage plan \"plan of elsewhere\" is not here: kept as it is",
            "reverse_site shop: its server certificate \"certificate of elsewhere\" is not here: kept as it is",
            "reverse_site shop: its trusted issuer \"issuer of elsewhere\" is not here: its trusted issuers are kept as they are",
            "client billing: its usage plan \"plan of elsewhere\" is not here: kept as it is",
            "client billing: its reverse site \"site of elsewhere\" is not here: its reverse sites are kept as they are"
          ] do
        assert warning in preview.warnings, inspect(preview.warnings)
      end

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.reverse_sites.unchanged == 1, inspect(results.reverse_sites)
      assert length(results.reverse_sites.warnings) == 3
      plan_id = plan.id
      certificate_id = certificate.id

      assert [%{default_usage_plan_id: ^plan_id, server_certificate_id: ^certificate_id}] =
               read_all(ReverseSite, ctx.target)

      assert [%{usage_plan_id: ^plan_id}] = read_all(Client, ctx.target)

      # With something else to write, the update still leaves them alone;
      # a null clears.
      docs = %{
        reverse_sites: [
          %{
            "name" => "shop",
            "upstream_port" => 9000,
            "default_usage_plan" => "plan of elsewhere",
            "server_certificate" => "certificate of elsewhere"
          }
        ],
        clients: [%{"display_name" => "billing", "usage_plan" => nil}]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)
      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)

      assert [
               %{
                 default_usage_plan_id: ^plan_id,
                 server_certificate_id: ^certificate_id,
                 upstream_port: 9000
               }
             ] = read_all(ReverseSite, ctx.target)

      assert [%{usage_plan_id: nil}] = read_all(Client, ctx.target)
    end

    test "what belongs to the installation says nothing when empty; a usage plan still clears",
         ctx do
      gold = usage_plan!(ctx.target, "gold")
      [site] = read_all(ReverseSite, ctx.target)
      {certificate, _fixture} = ReverseProxyTestHelpers.create_server_certificate!(ctx.target)
      certificate_id = certificate.id

      update!(site, ctx.target, %{
        default_usage_plan_id: gold.id,
        server_certificate_id: certificate_id
      })

      [staging] = read_all(Environment, ctx.target)
      update!(staging, ctx.target, %{git_branch: "release/prod"})

      # Dev's site has no certificate and no plan, its environment no
      # branch: the first two keys are absent, the plan is a null.
      {:ok, docs} = TenantResources.export(ctx.source.id)
      [doc] = docs.reverse_sites
      refute Map.has_key?(doc, "server_certificate")
      assert %{"default_usage_plan" => nil} = doc

      refute docs.environments
             |> Enum.find(&(&1["name"] == "staging"))
             |> Map.has_key?("git_branch")

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)

      assert [%{default_usage_plan_id: nil, server_certificate_id: ^certificate_id}] =
               read_all(ReverseSite, ctx.target)

      assert [%{git_branch: "release/prod"}] = read_all(Environment, ctx.target)

      # A file that states the null (one written before the keys were left
      # out, or by hand) keeps them too, and is no change.
      docs = %{
        environments: [%{"name" => "staging", "git_branch" => nil}],
        reverse_sites: [%{"name" => "shop", "server_certificate" => nil}]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :overwrite_all)
      assert preview.summary.reverse_sites.update == 0, inspect(preview.changes)
      assert preview.summary.environments.update == 0, inspect(preview.changes)

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :overwrite_all)
      assert results.reverse_sites.unchanged == 1, inspect(results.reverse_sites)
      assert results.environments.unchanged == 1, inspect(results.environments)
      assert [%{server_certificate_id: ^certificate_id}] = read_all(ReverseSite, ctx.target)
      assert [%{git_branch: "release/prod"}] = read_all(Environment, ctx.target)
    end

    test "a new record whose reference is not here is created without it", ctx do
      docs = %{
        clients: [
          %{
            "display_name" => "reports",
            "usage_plan" => "plan of elsewhere",
            "reverse_sites" => ["shop", "site of elsewhere"]
          }
        ]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)
      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
      assert results.clients.created == 1, inspect(results.clients)

      assert "reports: its usage plan \"plan of elsewhere\" is not here: left unset" in results.clients.warnings

      assert "reports: its reverse site \"site of elsewhere\" is not here: left out" in results.clients.warnings

      [site] = read_all(ReverseSite, ctx.target)

      assert %{usage_plan_id: nil, reverse_site_ids: [site_id]} =
               ctx.target
               |> then(&read_all(Client, &1, load: [:reverse_site_ids]))
               |> Enum.find(&(&1.display_name == "reports"))

      assert site_id == site.id
    end

    test "an update without hostnames keeps the site's; a new site needs them", ctx do
      [%{hostnames: held}] = read_all(ReverseSite, ctx.target, load: [:hostnames])

      docs = %{
        reverse_sites: [
          %{"name" => "shop", "upstream_port" => 9001},
          %{"name" => "cart", "upstream_host" => "cart.example.test", "upstream_port" => 9002}
        ]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)
      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
      assert results.reverse_sites.failed == 1
      assert results.reverse_sites.errors == ["cart: it has no hostnames"]

      assert [%{hostnames: ^held, upstream_port: 9001}] =
               read_all(ReverseSite, ctx.target, load: [:hostnames])
    end

    test "a sign-in method that is not known is left out, and the preview says so", ctx do
      docs = %{
        reverse_sites: [%{"name" => "shop", "sign_in_methods" => ["jwt", "smoke_signal_x1"]}]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.target, tenant_resources: docs)
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)

      assert "reverse_site shop: its sign_in_methods \"smoke_signal_x1\" is not known: left out" in preview.warnings

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.reverse_sites.updated == 1, inspect(results.reverse_sites)
      assert [%{sign_in_methods: [:jwt]}] = read_all(ReverseSite, ctx.target)
    end
  end

  defp usage_plan!(tenant, name) do
    Alternera.Accounts.UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: name, rate_requests: 100, rate_per_seconds: 60},
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp update!(record, tenant, attrs) do
    record
    |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id)
    |> Ash.update!(authorize?: false)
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
  describe "an actor below developer" do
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

    test "is answered nothing about a client by an apply either", ctx do
      # "billing" is here and "nobody" is not: the counts would say which.
      answer = fn name ->
        docs = %{clients: [%{"display_name" => name, "groups" => ["finance"]}]}
        {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

        {:ok, results} =
          Importer.apply_import(zip, ctx.source.id, :update_existing, actor: ctx.viewer)

        results.clients
      end

      assert answer.("billing") == answer.("nobody")

      assert %{created: 0, updated: 0, unchanged: 0, failed: 0, warnings: [warning]} =
               answer.("billing")

      assert warning =~ "clients are left out of the import"
    end
  end

  # Each record is written as the importing actor, under its own policy:
  # a developer writes systems and variables, a tenant admin alone the
  # environments.
  describe "a developer" do
    setup ctx do
      %{developer: TestHelpers.member_with_key(ctx.target, :developer)}
    end

    test "is refused the file's environments, and writes none", ctx do
      docs = %{environments: [%{"name" => "uat", "color" => "#22C55E"}]}
      {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :update_existing, actor: ctx.developer)

      assert %{created: 0, updated: 0, failed: 1} = results.environments
      refute Enum.any?(read_all(Environment, ctx.target), &(&1.name == "uat"))

      admin = TestHelpers.member_with_key(ctx.target, :tenant_admin)

      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :update_existing, actor: admin)

      assert %{created: 1, failed: 0} = results.environments
    end

    test "writes the file's systems and variables", ctx do
      docs = %{
        tenant_variables: [%{"key" => "REGION", "global" => true, "value" => "eu"}],
        systems: [%{"key" => "crm", "name" => "CRM", "kind" => "other", "endpoints" => []}]
      }

      {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :update_existing, actor: ctx.developer)

      assert %{created: 1, failed: 0} = results.tenant_variables
      assert %{created: 1, failed: 0} = results.systems
    end
  end
end
