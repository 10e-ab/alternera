defmodule Alternera.ExportImport.UsagePlansIssuersImportTest do
  @moduledoc """
  A tenant's usage plans and trusted issuers travel in an archive (format
  version 28), and a client carries its JWT subjects: a site and a client
  arrive in another tenant with their rate limits and their JWT trust. A
  plan is matched by its name and an issuer by its `issuer`; an issuer's
  auth profile, which holds a secret, travels by name only.
  """
  use Alternera.DataCase, async: true

  require Ash.Query

  alias Alternera.Accounts.{Client, ClientJwtSubject, TrustedIssuer, UsagePlan}
  alias Alternera.ExportImport.{Archive, Importer, TenantResources}
  alias Alternera.JwtTestHelpers
  alias Alternera.Proxy.ReverseSite
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers
  alias Alternera.Testing.AuthProfile

  @issuer "https://idp.example.com/"

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    plan = plan!(source, %{name: "gold", rate_requests: 100, rate_per_seconds: 60})

    issuer =
      JwtTestHelpers.create_issuer!(source, %{
        name: "idp",
        issuer: @issuer,
        unmapped_usage_plan_id: plan.id
      })

    site =
      ReverseProxyTestHelpers.create_reverse_site!(source,
        name: "shop",
        hostnames: ["shop-#{System.unique_integer([:positive])}.example.test"],
        upstream_port: 8443
      )

    update!(site, source, %{default_usage_plan_id: plan.id, trusted_issuer_ids: [issuer.id]})

    client =
      TestHelpers.create_client(source, %{
        display_name: "billing",
        auth_methods: [:jwt],
        usage_plan_id: plan.id,
        reverse_site_ids: [site.id]
      })

    JwtTestHelpers.map_subject!(client, issuer, "billing-service")

    %{source: source, target: target, plan: plan, issuer: issuer, client: client}
  end

  defp plan!(tenant, attrs) do
    UsagePlan
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, tenant.id), tenant: tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp update!(record, tenant, attrs) do
    record
    |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id)
    |> Ash.update!(authorize?: false)
  end

  defp profile!(tenant, name) do
    AuthProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        host_pattern: "idp-#{System.unique_integer([:positive])}.example.com",
        grant_type: :oauth2_client_credentials,
        token_url: "https://idp.example.com/token",
        client_id: "gate:proxy",
        client_secret: "s3cret&more"
      },
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  # A hostname is claimed install-wide, so the source's site moves to a
  # fresh one once exported: the target can then claim the exported names.
  defp export!(tenant) do
    {:ok, resources} = TenantResources.export(tenant.id)
    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: resources)

    for site <- read_all(ReverseSite, tenant) do
      update!(site, tenant, %{
        hostnames: ["moved-#{System.unique_integer([:positive])}.example.test"]
      })
    end

    zip
  end

  defp archive!(tenant, docs) do
    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: docs)
    zip
  end

  defp read_all(resource, tenant, opts \\ []) do
    resource
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(Keyword.merge([tenant: tenant.id, authorize?: false], opts))
  end

  defp subjects(tenant) do
    issuers = Map.new(read_all(TrustedIssuer, tenant), &{&1.id, &1.issuer})
    clients = Map.new(read_all(Client, tenant), &{&1.id, &1.display_name})

    ClientJwtSubject
    |> read_all(tenant)
    |> Enum.map(&{clients[&1.client_id], issuers[&1.trusted_issuer_id], &1.subject})
    |> Enum.sort()
  end

  test "the export carries the plans, the issuers and the clients' subjects", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert [
             %{
               "name" => "gold",
               "description" => nil,
               "rate_requests" => 100,
               "rate_per_seconds" => 60,
               "rate_burst" => 100,
               "quota_requests" => nil,
               "quota_period" => nil
             }
           ] = docs.usage_plans

    assert [
             %{
               "name" => "idp",
               "issuer" => @issuer,
               "kind" => "jwt",
               "audiences" => ["orders-api"],
               "unmapped_usage_plan" => "gold",
               "groups_claim" => nil
             } = issuer
           ] = docs.trusted_issuers

    # An auth profile never travels: absent when the issuer has none.
    refute Map.has_key?(issuer, "introspection_auth_profile")

    assert [%{"default_usage_plan" => "gold", "trusted_issuers" => ["idp"]}] = docs.reverse_sites

    assert [
             %{
               "usage_plan" => "gold",
               "jwt_subjects" => [%{"issuer" => @issuer, "subject" => "billing-service"}]
             }
           ] = docs.clients

    # For anyone but a tenant admin: no issuers, and no subjects stated.
    {:ok, docs} = TenantResources.export(ctx.source.id, trusted_issuers: false)
    assert docs.trusted_issuers == []
    refute docs.clients |> hd() |> Map.has_key?("jwt_subjects")
  end

  test "an archive files them under usage_plans/ and trusted_issuers/", ctx do
    {:ok, resources} = TenantResources.export(ctx.source.id)
    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: resources)
    {:ok, files} = :zip.unzip(zip, [:memory])
    names = Enum.map(files, fn {name, _bytes} -> to_string(name) end)

    assert "usage_plans/gold.yaml" in names
    assert "trusted_issuers/idp.yaml" in names
  end

  test "a site and a client arrive connected, and a second import is Unchanged", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.usage_plans == %{create: 1, update: 0, skip: 0}
    assert preview.summary.trusted_issuers == %{create: 1, update: 0, skip: 0}
    assert :usage_plans in preview.tenant_resource_groups
    assert :trusted_issuers in preview.tenant_resource_groups
    # The file's own plans and issuers count as present.
    refute Enum.any?(preview.warnings, &(&1 =~ "is not here")), inspect(preview.warnings)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)

    for group <- [:usage_plans, :trusted_issuers, :reverse_sites, :clients] do
      assert %{created: 1, failed: 0, errors: []} = results[group], inspect(results[group])
    end

    assert [%{id: plan_id, name: "gold", rate_requests: 100, rate_burst: 100}] =
             read_all(UsagePlan, ctx.target)

    assert [
             %{
               id: issuer_id,
               issuer: @issuer,
               name: "idp",
               kind: :jwt,
               audiences: ["orders-api"],
               unmapped_usage_plan_id: ^plan_id
             }
           ] = read_all(TrustedIssuer, ctx.target)

    assert [%{default_usage_plan_id: ^plan_id, trusted_issuer_ids: [^issuer_id]}] =
             read_all(ReverseSite, ctx.target)

    assert [%{usage_plan_id: ^plan_id}] = read_all(Client, ctx.target)
    assert subjects(ctx.target) == [{"billing", @issuer, "billing-service"}]

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)

    for group <- [:usage_plans, :trusted_issuers, :reverse_sites, :clients] do
      assert %{created: 0, updated: 0, unchanged: 1, failed: 0} = again[group],
             inspect(again[group])
    end

    {:ok, skipped} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert skipped.usage_plans.skipped == 1
    assert skipped.trusted_issuers.skipped == 1
  end

  describe "an update" do
    setup ctx do
      {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
      :ok
    end

    test "changes a plan's limits, and a cleared limit clears", ctx do
      update!(ctx.plan, ctx.source, %{
        rate_requests: 5,
        rate_per_seconds: 1,
        rate_burst: 9,
        quota_requests: 1000,
        quota_period: :day,
        description: "partners"
      })

      zip = export!(ctx.source)
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
      assert preview.summary.usage_plans == %{create: 0, update: 1, skip: 0}

      assert %{diff: %{"rate_requests" => %{from: 100, to: 5}, "quota_period" => %{to: "day"}}} =
               Enum.find(preview.changes, &(&1.resource_type == "usage_plan"))

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.usage_plans.updated == 1, inspect(results.usage_plans)

      assert [
               %{
                 rate_requests: 5,
                 rate_per_seconds: 1,
                 rate_burst: 9,
                 quota_requests: 1000,
                 quota_period: :day,
                 description: "partners"
               }
             ] = read_all(UsagePlan, ctx.target)

      [plan] = read_all(UsagePlan, ctx.source)

      update!(plan, ctx.source, %{
        rate_requests: nil,
        rate_per_seconds: nil,
        rate_burst: nil,
        description: nil
      })

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert results.usage_plans.updated == 1, inspect(results.usage_plans)

      assert [
               %{
                 rate_requests: nil,
                 rate_per_seconds: nil,
                 rate_burst: nil,
                 quota_requests: 1000,
                 description: nil
               }
             ] = read_all(UsagePlan, ctx.target)
    end

    test "changes an issuer matched by its issuer, its name included", ctx do
      update!(ctx.issuer, ctx.source, %{
        name: "identity provider",
        audiences: ["orders-api", "billing-api"],
        subject_claim: "client_id",
        unmapped_usage_plan_id: nil,
        accept_unmapped_subjects: true
      })

      zip = export!(ctx.source)
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
      assert preview.valid, inspect(preview.errors)
      assert preview.summary.trusted_issuers == %{create: 0, update: 1, skip: 0}
      # The site names the issuer by its new name, which the file brings.
      refute Enum.any?(preview.warnings, &(&1 =~ "is not here")), inspect(preview.warnings)

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.trusted_issuers.updated == 1, inspect(results.trusted_issuers)

      assert [
               %{
                 id: issuer_id,
                 name: "identity provider",
                 audiences: ["orders-api", "billing-api"],
                 subject_claim: "client_id",
                 unmapped_usage_plan_id: nil,
                 accept_unmapped_subjects: true
               }
             ] = read_all(TrustedIssuer, ctx.target)

      assert [%{trusted_issuer_ids: [^issuer_id]}] = read_all(ReverseSite, ctx.target)
    end

    test "makes a client's subjects the file's, and a subject moves between clients", ctx do
      other =
        TestHelpers.create_client(ctx.source, %{display_name: "reports", auth_methods: [:jwt]})

      JwtTestHelpers.map_subject!(ctx.client, ctx.issuer, "second")

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert %{created: 1, updated: 1, errors: []} = results.clients, inspect(results.clients)

      assert subjects(ctx.target) == [
               {"billing", @issuer, "billing-service"},
               {"billing", @issuer, "second"}
             ]

      # "second" moves to the other client, and "billing-service" goes.
      for subject <- read_all(ClientJwtSubject, ctx.source) do
        Ash.destroy!(subject, authorize?: false)
      end

      JwtTestHelpers.map_subject!(other, ctx.issuer, "second")

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert %{updated: 2, errors: []} = results.clients, inspect(results.clients)
      assert subjects(ctx.target) == [{"reports", @issuer, "second"}]

      {:ok, again} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert again.clients.unchanged == 2, inspect(again.clients)
    end

    test "leaves the subjects alone when the document does not state them", ctx do
      zip = archive!(ctx.target, %{clients: [%{"display_name" => "billing", "groups" => ["x"]}]})

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.clients.updated == 1, inspect(results.clients)
      assert subjects(ctx.target) == [{"billing", @issuer, "billing-service"}]
    end

    test "keeps the subjects when one names an issuer that is not here", ctx do
      docs = %{
        clients: [
          %{
            "display_name" => "billing",
            "jwt_subjects" => [%{"issuer" => "https://elsewhere.example/", "subject" => "x"}]
          }
        ]
      }

      zip = archive!(ctx.target, docs)
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
      assert preview.valid, inspect(preview.errors)
      assert preview.summary.clients.update == 0

      assert ("client billing: its JWT subject \"x\" names the trusted issuer " <>
                "\"https://elsewhere.example/\", which is not here: its JWT subjects are " <>
                "kept as they are") in preview.warnings

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.clients.unchanged == 1, inspect(results.clients)
      assert subjects(ctx.target) == [{"billing", @issuer, "billing-service"}]
    end

    test "does not take a subject from a client the file does not name", ctx do
      docs = %{
        clients: [
          %{
            "display_name" => "newcomer",
            "auth_methods" => ["jwt"],
            "jwt_subjects" => [
              %{"issuer" => @issuer, "subject" => "billing-service"},
              %{"issuer" => @issuer, "subject" => "fresh"}
            ]
          }
        ]
      }

      {:ok, results} =
        Importer.apply_import(archive!(ctx.target, docs), ctx.target.id, :update_existing)

      assert results.clients.created == 1, inspect(results.clients)

      assert ~s(newcomer: its JWT subject "billing-service" is client "billing"'s here: left out) in results.clients.warnings

      assert subjects(ctx.target) == [
               {"billing", @issuer, "billing-service"},
               {"newcomer", @issuer, "fresh"}
             ]
    end
  end

  describe "an issuer's auth profile" do
    setup ctx do
      profile = profile!(ctx.source, "introspector")

      update!(ctx.issuer, ctx.source, %{
        kind: :introspection,
        introspection_url: "https://idp.example.com/introspect",
        introspection_auth_profile_id: profile.id
      })

      :ok
    end

    test "travels by name, and never its secret", ctx do
      {:ok, docs} = TenantResources.export(ctx.source.id)
      [issuer] = docs.trusted_issuers
      assert issuer["introspection_auth_profile"] == "introspector"
      refute inspect(docs) =~ "s3cret"
      refute inspect(docs) =~ "gate:proxy"
    end

    test "is found by name where the target has it", ctx do
      profile = profile!(ctx.target, "introspector")

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
      assert results.trusted_issuers.created == 1, inspect(results.trusted_issuers)
      profile_id = profile.id

      assert [%{kind: :introspection, introspection_auth_profile_id: ^profile_id}] =
               read_all(TrustedIssuer, ctx.target)
    end

    test "a new introspection issuer without it is left out, with a warning", ctx do
      zip = export!(ctx.source)

      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
      assert preview.valid, inspect(preview.errors)

      assert Enum.any?(
               preview.warnings,
               &(&1 =~
                   "trusted_issuer #{@issuer}: it is checked by introspection and its auth profile \"introspector\" is not here")
             ),
             inspect(preview.warnings)

      # The site then finds no such issuer, and says so.
      assert "reverse_site shop: its trusted issuer \"idp\" is not here: left out" in preview.warnings

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
      assert %{created: 0, failed: 1} = results.trusted_issuers
      assert results.reverse_sites.created == 1, inspect(results.reverse_sites)
      assert read_all(TrustedIssuer, ctx.target) == []
    end

    test "an update keeps the profile the issuer has here", ctx do
      profile = profile!(ctx.target, "local introspector")

      JwtTestHelpers.create_issuer!(ctx.target, %{
        issuer: @issuer,
        kind: :introspection,
        introspection_url: "https://idp.example.com/old",
        introspection_auth_profile_id: profile.id
      })

      {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
      assert results.trusted_issuers.updated == 1, inspect(results.trusted_issuers)

      assert "#{@issuer}: its auth profile \"introspector\" is not here: kept as it is" in results.trusted_issuers.warnings

      profile_id = profile.id

      assert [
               %{
                 introspection_url: "https://idp.example.com/introspect",
                 introspection_auth_profile_id: ^profile_id
               }
             ] = read_all(TrustedIssuer, ctx.target)
    end
  end

  test "an issuer without an auth profile says nothing about the one the target's has", ctx do
    profile = profile!(ctx.target, "local introspector")
    profile_id = profile.id

    JwtTestHelpers.create_issuer!(ctx.target, %{
      issuer: @issuer,
      kind: :introspection,
      introspection_url: "https://idp.example.com/introspect",
      introspection_auth_profile_id: profile_id
    })

    # Stated as a null by hand; the name changes, so the issuer is written.
    docs = %{
      trusted_issuers: [
        %{"issuer" => @issuer, "name" => "renamed", "introspection_auth_profile" => nil}
      ]
    }

    {:ok, results} =
      Importer.apply_import(archive!(ctx.target, docs), ctx.target.id, :overwrite_all)

    assert results.trusted_issuers.updated == 1, inspect(results.trusted_issuers)

    assert [%{name: "renamed", introspection_auth_profile_id: ^profile_id}] =
             read_all(TrustedIssuer, ctx.target)
  end

  describe "a subject another client of the file holds" do
    setup ctx do
      {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

      [issuer] = read_all(TrustedIssuer, ctx.target)
      reports = TestHelpers.create_client(ctx.target, %{display_name: "reports"})
      JwtTestHelpers.map_subject!(reports, issuer, "reports-old")

      # "reports" claims "billing-service", which "billing" has here.
      claim = %{
        "display_name" => "reports",
        "jwt_subjects" => [%{"issuer" => @issuer, "subject" => "billing-service"}]
      }

      %{claim: claim}
    end

    test "is not free when its owner's document keeps it", ctx do
      keeps = %{
        "display_name" => "billing",
        "groups" => ["x"],
        "jwt_subjects" => [%{"issuer" => @issuer, "subject" => "billing-service"}]
      }

      zip = archive!(ctx.target, %{clients: [keeps, ctx.claim]})

      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)

      assert (~s(client reports: its JWT subject "billing-service" is client "billing"'s ) <>
                "here: its JWT subjects are kept as they are") in preview.warnings

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.clients.errors == [], inspect(results.clients)

      # "reports" keeps the subject it had: nothing was removed for an
      # addition that cannot be made.
      assert subjects(ctx.target) == [
               {"billing", @issuer, "billing-service"},
               {"reports", @issuer, "reports-old"}
             ]
    end

    test "is not free when its owner's document does not state its subjects", ctx do
      silent = %{"display_name" => "billing", "groups" => ["x"]}
      zip = archive!(ctx.target, %{clients: [silent, ctx.claim]})

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert results.clients.errors == [], inspect(results.clients)

      assert subjects(ctx.target) == [
               {"billing", @issuer, "billing-service"},
               {"reports", @issuer, "reports-old"}
             ]
    end

    test "moves when its owner's document gives it up", ctx do
      gives_up = %{"display_name" => "billing", "jwt_subjects" => []}
      zip = archive!(ctx.target, %{clients: [ctx.claim, gives_up]})

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert %{updated: 2, errors: []} = results.clients, inspect(results.clients)
      assert subjects(ctx.target) == [{"reports", @issuer, "billing-service"}]
    end
  end

  test "an include toggle leaves the plans and the issuers out", ctx do
    zip = export!(ctx.source)

    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, :create_only,
        include_usage_plans: false,
        include_trusted_issuers: false
      )

    assert read_all(UsagePlan, ctx.target) == []
    assert read_all(TrustedIssuer, ctx.target) == []
    assert results.reverse_sites.created == 1, inspect(results.reverse_sites)

    assert "shop: its usage plan \"gold\" is not here: left unset" in results.reverse_sites.warnings

    assert Enum.any?(results.clients.warnings, &(&1 =~ "its JWT subject \"billing-service\""))
    assert subjects(ctx.target) == []
  end

  test "anyone but a tenant admin is shown no issuer and no subject in a preview", ctx do
    viewer = TestHelpers.create_user(%{})
    TestHelpers.create_membership(viewer, ctx.source, "test_admin")
    viewer = TestHelpers.with_api_key(viewer, :test_admin)

    docs = %{
      trusted_issuers: [%{"issuer" => @issuer, "name" => "renamed"}],
      clients: [%{"display_name" => "billing", "jwt_subjects" => []}]
    }

    zip = archive!(ctx.source, docs)

    {:ok, preview} = Importer.validate(zip, ctx.source.id, mode: :update_existing, actor: viewer)
    refute inspect(preview.changes) =~ "billing-service"
    refute Enum.any?(preview.changes, &(&1.resource_type == "trusted_issuer"))
    assert Enum.any?(preview.warnings, &(&1 =~ "trusted issuers and its clients' JWT subjects"))

    {:ok, admin_view} = Importer.validate(zip, ctx.source.id, mode: :update_existing)
    assert inspect(admin_view.changes) =~ "billing-service"
    assert Enum.any?(admin_view.changes, &(&1.resource_type == "trusted_issuer"))

    # Nor is anything of them planned by an apply, whose counts would
    # answer what the preview withholds.
    {:ok, results} =
      Importer.apply_import(zip, ctx.source.id, :update_existing, actor: viewer)

    assert %{updated: 0, unchanged: 0, failed: 0, warnings: [warning]} = results.trusted_issuers
    assert warning =~ "trusted issuers and its clients' JWT subjects are left out of the import"
    assert [%{name: "idp"}] = read_all(TrustedIssuer, ctx.source)
    assert subjects(ctx.source) == [{"billing", @issuer, "billing-service"}]
  end
end
