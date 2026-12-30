defmodule Alternera.Landscape.SystemsTest do
  @moduledoc """
  The system registry (spec 070) against the database: systems and
  endpoints, tie refusal, access by role, deletion, derived configuration,
  and the traffic and unassigned hosts.
  """

  use Alternera.DataCase, async: true

  import Alternera.ListFixtures

  require Ash.Query

  alias Alternera.Accounts.MemberName
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Links
  alias Alternera.Landscape.Matcher
  alias Alternera.Landscape.Systems
  alias Alternera.Landscape.Traffic
  alias Alternera.Partition.UUIDv7
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    {:ok, tenant: tenant, admin: admin}
  end

  # On the tenant, as a signed-in user is: reverse sites are read only in
  # the actor's current tenant.
  defp member(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  defp system!(ctx, key, patterns) do
    {:ok, system} =
      Systems.create(
        ctx.tenant.id,
        ctx.admin,
        %{key: key, name: String.upcase(key)},
        Enum.map(patterns, &%{host_pattern: &1})
      )

    system
  end

  defp error_text(error), do: Exception.message(error)

  describe "systems and endpoints" do
    test "a system is created with its endpoints, normalised", ctx do
      system = system!(ctx, "erp", ["API.erp.example.", "*.erp.example:8443"])

      assert system.kind == :other
      assert system.lifecycle == :active
      assert system.criticality == :medium

      assert system.endpoints |> Enum.map(& &1.host_pattern) |> Enum.sort() ==
               ["*.erp.example:8443", "api.erp.example"]
    end

    test "a key of 16 characters is read as a key, not as a raw id", ctx do
      system = system!(ctx, "browser-services", [])
      assert {:ok, %{id: id}} = Systems.get(ctx.tenant.id, ctx.admin, "browser-services")
      assert id == system.id
      assert {:ok, %{id: ^id}} = Systems.get(ctx.tenant.id, ctx.admin, system.id)
    end

    test "the last change names who made it", ctx do
      system = system!(ctx, "erp", [])
      {:ok, system} = Systems.update(system, ctx.admin, %{what_it_is: "The ledger."})
      assert {who, %DateTime{}} = Systems.last_change(system)
      assert who == MemberName.shown(ctx.admin)
    end

    test "the key is unique in the tenant", ctx do
      system!(ctx, "erp", [])

      assert {:error, error} =
               Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "Other"})

      assert error_text(error) =~ "another system of the tenant has this key"
    end

    test "an endpoint that ties with another system's is refused, naming it", ctx do
      system!(ctx, "erp", ["api.erp.example"])
      billing = system!(ctx, "billing", [])

      assert {:error, error} =
               Systems.add_endpoint(billing, ctx.admin, %{host_pattern: "api.erp.example"})

      assert error_text(error) =~ "already belongs to the system ERP (erp)"
    end

    test "a tie inside a new system's own endpoints refuses the whole system", ctx do
      system!(ctx, "erp", ["api.erp.example"])

      assert {:error, error} =
               Systems.create(ctx.tenant.id, ctx.admin, %{key: "b", name: "B"}, [
                 %{host_pattern: "b.example"},
                 %{host_pattern: "api.erp.example"}
               ])

      assert error_text(error) =~ "ERP (erp)"
      assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "b")
    end

    test "a copy in the same system is refused as a copy", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])

      assert {:error, error} =
               Systems.add_endpoint(erp, ctx.admin, %{host_pattern: "API.erp.example"})

      assert error_text(error) =~ "the system already has the endpoint api.erp.example"
    end

    test "endpoints of different specificity do not tie", ctx do
      system!(ctx, "web", ["*.example.com", "api.example.com"])
      billing = system!(ctx, "billing", [])

      assert {:ok, _} =
               Systems.add_endpoint(billing, ctx.admin, %{host_pattern: "billing.example.com"})

      assert {:ok, _} =
               Systems.add_endpoint(billing, ctx.admin, %{host_pattern: "*.billing.example.com"})

      assert {:ok, _} =
               Systems.add_endpoint(billing, ctx.admin, %{host_pattern: "api.example.com:8443"})
    end

    test "environment scopes: every environment overlaps each one; two single ones do not", ctx do
      staging = environment!(ctx.tenant, "Staging")
      production = environment!(ctx.tenant, "Production")

      a = system!(ctx, "a", [])
      b = system!(ctx, "b", [])

      assert {:ok, _} =
               Systems.add_endpoint(a, ctx.admin, %{
                 host_pattern: "api.example",
                 environment_id: staging.id
               })

      assert {:ok, _} =
               Systems.add_endpoint(b, ctx.admin, %{
                 host_pattern: "api.example",
                 environment_id: production.id
               })

      assert {:error, error} =
               Systems.add_endpoint(system!(ctx, "c", []), ctx.admin, %{
                 host_pattern: "api.example"
               })

      assert error_text(error) =~ "in the environment"
    end

    test "an endpoint matching every host, a glob and a regex are refused", ctx do
      erp = system!(ctx, "erp", [])

      for {pattern, text} <- [
            {"*", "every host"},
            {"*:443", "every host"},
            {"api-*.example", "globs and regular expressions"},
            {"^api$", "globs and regular expressions"}
          ] do
        assert {:error, error} = Systems.add_endpoint(erp, ctx.admin, %{host_pattern: pattern})
        assert error_text(error) =~ text
      end
    end

    test "deleting a system deletes its endpoints and nothing else", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])

      pipeline =
        PipelineFactory.insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          host_pattern: "api.erp.example"
        })

      assert :ok = Systems.delete(erp, ctx.admin)
      assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
      assert {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
      assert Matcher.entries(matcher) == []

      assert {:ok, %{host_pattern: "api.erp.example"}} =
               Ash.get(Pipeline, pipeline.id,
                 authorize?: false,
                 tenant: ctx.tenant.id
               )
    end

    test "changes are kept as versions, with who made them", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])
      {:ok, _} = Systems.update(erp, ctx.admin, %{lifecycle: :retiring})

      versions =
        ExternalSystem.Version
        |> Ash.Query.filter(version_source_id == ^erp.id)
        |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)

      assert versions |> Enum.map(& &1.version_action_name) |> Enum.sort() == [:create, :update]
      assert Enum.all?(versions, &(&1.user_id == ctx.admin.id))
    end
  end

  describe "access by role" do
    test "a log_viewer reads and cannot write", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])
      reader = member(ctx.tenant, "log_viewer")

      assert {:ok, [%{key: "erp", endpoints: [_]}]} = Systems.list(ctx.tenant.id, reader)

      assert {:error, %Ash.Error.Forbidden{}} =
               Systems.create(ctx.tenant.id, reader, %{key: "x", name: "X"})

      assert {:error, %Ash.Error.Forbidden{}} =
               Systems.update(erp, reader, %{name: "Renamed"})

      assert {:error, %Ash.Error.Forbidden{}} =
               Systems.add_endpoint(erp, reader, %{host_pattern: "b.erp.example"})

      assert {:error, %Ash.Error.Forbidden{}} = Systems.delete(erp, reader)

      assert {:error, _forbidden} = Systems.dismiss(ctx.tenant.id, reader, ["x.example"])
    end

    test "a developer writes systems, their hosts and the ignored hosts", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])
      developer = member(ctx.tenant, "developer")

      assert {:ok, %{key: "crm"}} =
               Systems.create(ctx.tenant.id, developer, %{key: "crm", name: "CRM"})

      assert {:ok, %{name: "Renamed"}} = Systems.update(erp, developer, %{name: "Renamed"})

      assert {:ok, _endpoint} =
               Systems.add_endpoint(erp, developer, %{host_pattern: "b.erp.example"})

      assert {:ok, _} = Systems.dismiss(ctx.tenant.id, developer, ["x.example"])
      assert {:ok, _} = Systems.restore(ctx.tenant.id, developer, ["x.example"])

      {:ok, erp} = Systems.get(ctx.tenant.id, developer, "erp")
      assert :ok = Systems.delete(erp, developer)
      assert {:ok, nil} = Systems.get(ctx.tenant.id, developer, "erp")
    end

    test "a member of another tenant sees nothing", ctx do
      system!(ctx, "erp", [])
      other = TestHelpers.create_tenant()
      stranger = member(other, "tenant_admin")

      assert {:ok, []} = Systems.list(ctx.tenant.id, stranger)
    end
  end

  describe "derived configuration" do
    test "lists the objects whose host matches, full or partial", ctx do
      erp = system!(ctx, "erp", ["api.erp.example", "auth.erp.example"])

      RP.create_reverse_site!(ctx.tenant,
        name: "ERP front",
        hostname: "erp.customer.example",
        upstream_host: "api.erp.example",
        upstream_port: 443
      )

      RP.create_reverse_site!(ctx.tenant,
        name: "Called as the ERP",
        hostname: "api.erp.example",
        upstream_host: "backend.other.example",
        upstream_port: 80
      )

      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "ERP orders",
        host_pattern: "api.erp.example"
      })

      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "Everything in example",
        host_pattern: "*.example"
      })

      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "Any host",
        host_pattern: "*"
      })

      {:ok, _profile} =
        Alternera.Testing.AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ERP login",
            host_pattern: "auth.erp.example",
            grant_type: :oauth2_client_credentials,
            token_url: "https://auth.erp.example/token",
            client_id: "client",
            client_secret: "secret"
          },
          tenant: ctx.tenant.id,
          authorize?: false
        )
        |> Ash.create()

      {:ok, _definition} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "ERP API",
            namespace: "erp",
            hosts: ["*.erp.example"],
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "ERP", "version" => "1"},
              "paths" => %{}
            }
          },
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
      links = ctx.tenant.id |> Links.read_objects() |> Links.for_system(matcher, erp.id)

      assert {:ok, [%{name: "ERP front", match: :full}]} = links.reverse_sites

      assert {:ok,
              [
                %{name: "ERP orders", match: :full},
                %{name: "Everything in example", match: :partial}
              ]} = links.pipelines

      assert {:ok, [%{name: "ERP login", match: :full}]} = links.auth_profiles
      # Wider than the system's two exact hosts.
      assert {:ok, [%{name: "ERP API", match: :partial, hosts: ["*.erp.example"]}]} =
               links.api_definitions

      assert {:ok, []} = links.ca_certificates
    end
  end

  describe "traffic and unassigned hosts" do
    defp window do
      now = UUIDv7.now()
      {DateTime.add(now, -60, :minute), now}
    end

    defp traffic!(tenant) do
      {from, to} = window()
      {:ok, rows} = Traffic.read(tenant.id, from, to)
      rows
    end

    test "unassigned lists each host no system claims, with its figures", ctx do
      create_outbound_connection(ctx.tenant, %{
        host: "api.erp.example",
        bytes_sent: 10,
        bytes_received: 90
      })

      create_outbound_connection(ctx.tenant, %{host: "cdn.example", bytes_received: 5})

      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
      rows = traffic!(ctx.tenant)

      assert [
               %{host: "api.erp.example", connections: 1, bytes_total: 100, ports: [443]},
               %{host: "cdn.example"}
             ] = Traffic.unassigned(rows, matcher, MapSet.new())
    end

    test "a system created from a host takes its traffic and the host leaves the list", ctx do
      create_outbound_connection(ctx.tenant, %{host: "api.erp.example", bytes_received: 90})
      create_outbound_connection(ctx.tenant, %{host: "cdn.example"})

      erp = system!(ctx, "erp", ["api.erp.example"])
      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
      rows = traffic!(ctx.tenant)

      assert [%{host: "cdn.example"}] = Traffic.unassigned(rows, matcher, MapSet.new())

      assert [%{host: "api.erp.example", bytes_received: 90}] =
               Traffic.for_system(rows, matcher, erp.id)
    end

    test "a suffix endpoint claims the hosts below it", ctx do
      create_outbound_connection(ctx.tenant, %{host: "api.erp.example"})
      create_outbound_connection(ctx.tenant, %{host: "auth.erp.example"})

      erp = system!(ctx, "erp", ["*.erp.example"])
      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
      rows = traffic!(ctx.tenant)

      assert Traffic.unassigned(rows, matcher, MapSet.new()) == []

      assert %{hosts: 2, connections: 2} =
               rows |> Traffic.for_system(matcher, erp.id) |> Traffic.totals()
    end

    test "the more specific endpoint takes the traffic", ctx do
      create_outbound_connection(ctx.tenant, %{host: "billing.example.com"})
      create_outbound_connection(ctx.tenant, %{host: "shop.example.com"})

      web = system!(ctx, "web", ["*.example.com"])
      billing = system!(ctx, "billing", ["billing.example.com"])
      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
      rows = traffic!(ctx.tenant)

      assert [%{host: "billing.example.com"}] = Traffic.for_system(rows, matcher, billing.id)
      assert [%{host: "shop.example.com"}] = Traffic.for_system(rows, matcher, web.id)
    end

    test "passthrough tunnels and WebSocket sessions count", ctx do
      create_inbound_connection(ctx.tenant, %{
        connection_type: :passthrough,
        target_host: "vault.example",
        target_port: 443
      })

      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)

      assert [%{host: "vault.example", protocols: [:passthrough]}] =
               Traffic.unassigned(traffic!(ctx.tenant), matcher, MapSet.new())
    end

    test "a dismissed host leaves the list and comes back when restored", ctx do
      create_outbound_connection(ctx.tenant, %{host: "telemetry.example"})
      {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)

      assert {:ok, 1} = Systems.dismiss(ctx.tenant.id, ctx.admin, ["Telemetry.example."])
      assert {:ok, 1} = Systems.dismiss(ctx.tenant.id, ctx.admin, ["telemetry.example"])
      {:ok, [%{host: "telemetry.example"}]} = Systems.dismissed_hosts(ctx.tenant.id, ctx.admin)

      dismissed = MapSet.new(["telemetry.example"])
      rows = traffic!(ctx.tenant)
      assert Traffic.unassigned(rows, matcher, dismissed) == []
      assert [%{host: "telemetry.example"}] = Traffic.dismissed(rows, matcher, dismissed)

      assert {:ok, 1} = Systems.restore(ctx.tenant.id, ctx.admin, ["telemetry.example"])
      assert {:ok, []} = Systems.dismissed_hosts(ctx.tenant.id, ctx.admin)
    end

    test "add_hosts adds exact endpoints, all or none", ctx do
      system!(ctx, "erp", ["api.erp.example"])
      crm = system!(ctx, "crm", [])

      assert {:error, _tie} =
               Systems.add_hosts(crm, ctx.admin, ["crm.example", "api.erp.example"])

      assert {:ok, %{endpoints: []}} = Systems.get(ctx.tenant.id, ctx.admin, "crm")

      assert {:ok, [_, _]} = Systems.add_hosts(crm, ctx.admin, ["crm.example", "www.crm.example"])
    end
  end

  test "suggest_key/1" do
    assert Systems.suggest_key("ERP (SAP) — Production") == "erp-sap-production"
    assert Systems.suggest_key("Ünïcode") == "unicode"
    assert Systems.suggest_key("—") == "system"
  end

  defp environment!(tenant, name) do
    Alternera.Testing.Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id, authorize?: false)
    |> Ash.create!()
  end
end
