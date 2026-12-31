defmodule Alternera.Mcp.SystemToolsTest do
  @moduledoc """
  The system registry's MCP tools (spec 070, FR-017): the same answers and
  the same access rules as the Systems screen.
  """

  use Alternera.DataCase, async: true

  import Alternera.ListFixtures

  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.SystemTools
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(action, args, ctx, actor \\ nil) do
    SystemTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  test "a system is created, listed, read, changed and deleted", ctx do
    assert {:ok,
            %{id: id, key: "erp-sap", kind: :erp, endpoints: [%{host_pattern: "api.erp.example"}]}} =
             run(
               :create_system,
               %{name: "ERP SAP", kind: :erp, endpoints: ["API.erp.example"]},
               ctx
             )

    # In short: what tells systems apart. The rest is get_system's.
    assert {:ok, %{count: 1, systems: [%{id: ^id, key: "erp-sap"} = listed]}} =
             run(:list_systems, %{}, ctx)

    assert listed.hosts == ["api.erp.example"]
    refute Map.has_key?(listed, :people)

    PipelineFactory.insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Orders",
      host_pattern: "api.erp.example"
    })

    # An API key's user has no current tenant; the reverse site, read only
    # in one's current tenant, must be listed all the same.
    Alternera.ReverseProxyTestHelpers.create_reverse_site!(ctx.tenant,
      name: "ERP front",
      hostname: "erp.customer.example",
      upstream_host: "api.erp.example",
      upstream_port: 443
    )

    assert {:ok,
            %{
              configuration: %{
                pipelines: [%{name: "Orders", match: :full}],
                reverse_sites: [%{name: "ERP front", match: :full}]
              }
            }} = run(:get_system, %{system: "erp-sap"}, ctx)

    assert {:ok, %{lifecycle: :retiring, description: "Old"}} =
             run(:update_system, %{system: id, lifecycle: :retiring, description: "Old"}, ctx)

    assert {:ok, %{description: nil}} =
             run(:update_system, %{system: id, description: ""}, ctx)

    assert {:ok, %{deleted: true}} = run(:delete_system, %{system: "erp-sap"}, ctx)
    assert {:error, message} = run(:get_system, %{system: "erp-sap"}, ctx)
    assert inspect(message) =~ "System not found"
  end

  test "the page's prose, run by and the yes rule are written and read; calls are counted",
       ctx do
    assert {:ok, %{id: id, what_it_is: "The ledger.", run_by: "Finance IT", requires_yes: true}} =
             run(
               :create_system,
               %{
                 name: "ERP",
                 endpoints: ["api.erp.example"],
                 what_it_is: "The ledger.",
                 run_by: "Finance IT",
                 requires_yes: true
               },
               ctx
             )

    assert {:ok, %{used_for: "Invoices", what_it_is: "The ledger."}} =
             run(:update_system, %{system: id, used_for: "Invoices"}, ctx)

    assert {:ok, %{run_by: nil, good_to_know: "Slow on Mondays"}} =
             run(:update_system, %{system: id, run_by: "", good_to_know: "Slow on Mondays"}, ctx)

    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/a", status_code: 502})
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/b"})

    assert {:ok, %{calls_7_days: %{calls: 2, failed: 1}}} =
             run(:get_system, %{system: "erp"}, ctx)
  end

  test "the screen and the tools see the same system", ctx do
    {:ok, _} = run(:create_system, %{name: "CRM", endpoints: ["*.crm.example"]}, ctx)
    {:ok, [system]} = Systems.list(ctx.tenant.id, ctx.actor)

    assert {:ok, %{id: id, endpoints: [%{host_pattern: "*.crm.example"}]}} =
             run(:get_system, %{system: "crm"}, ctx)

    assert id == system.id
  end

  test "endpoints are added, changed and removed; a tie names the other system", ctx do
    {:ok, _} = run(:create_system, %{name: "ERP", endpoints: ["api.erp.example"]}, ctx)
    {:ok, _} = run(:create_system, %{name: "Billing"}, ctx)

    assert {:error, error} =
             run(:add_system_endpoint, %{system: "billing", host_pattern: "api.erp.example"}, ctx)

    assert inspect(error) =~ "ERP (erp)"

    assert {:ok, %{id: endpoint_id, host_pattern: "*.billing.example"}} =
             run(
               :add_system_endpoint,
               %{system: "billing", host_pattern: "*.billing.example"},
               ctx
             )

    assert {:ok, %{host_pattern: "billing.example:8443"}} =
             run(
               :update_system_endpoint,
               %{endpoint_id: endpoint_id, host_pattern: "billing.example:8443"},
               ctx
             )

    assert {:error, error} =
             run(
               :update_system_endpoint,
               %{endpoint_id: endpoint_id, environment: "Nowhere"},
               ctx
             )

    assert inspect(error) =~ "Environment not found"

    assert {:ok, %{deleted: true}} =
             run(:delete_system_endpoint, %{endpoint_id: endpoint_id}, ctx)
  end

  test "traffic per system, unassigned hosts, dismiss and restore", ctx do
    create_outbound_connection(ctx.tenant, %{host: "api.erp.example", bytes_received: 90})
    create_outbound_connection(ctx.tenant, %{host: "telemetry.example"})

    assert {:ok, %{count: 2}} = run(:list_unassigned_hosts, %{}, ctx)

    {:ok, _} = run(:create_system, %{name: "ERP", endpoints: ["*.erp.example"]}, ctx)

    assert {:ok,
            %{hosts: [%{host: "api.erp.example"}], total: %{connections: 1, bytes_received: 90}}} =
             run(:get_system_traffic, %{system: "erp", days: 1}, ctx)

    assert {:ok, %{dismissed: 1}} = run(:dismiss_hosts, %{hosts: ["telemetry.example"]}, ctx)

    assert {:ok, %{count: 0, dismissed: [%{host: "telemetry.example"}]}} =
             run(:list_unassigned_hosts, %{include_dismissed: true}, ctx)

    assert {:ok, %{restored: 1}} = run(:restore_hosts, %{hosts: ["telemetry.example"]}, ctx)
    assert {:ok, %{count: 1}} = run(:list_unassigned_hosts, %{}, ctx)
  end

  test "a developer key writes as a tenant admin's does", ctx do
    developer = TestHelpers.member_with_key(ctx.tenant, :developer)

    assert {:ok, %{key: "erp"}} =
             run(:create_system, %{name: "ERP", endpoints: ["api.erp.example"]}, ctx, developer)

    assert {:ok, %{name: "ERP 2"}} =
             run(:update_system, %{system: "erp", name: "ERP 2"}, ctx, developer)

    assert {:ok, _} =
             run(
               :add_system_endpoint,
               %{system: "erp", host_pattern: "b.erp.example"},
               ctx,
               developer
             )

    assert {:ok, %{dismissed: 1}} = run(:dismiss_hosts, %{hosts: ["x.example"]}, ctx, developer)
    assert {:ok, %{restored: 1}} = run(:restore_hosts, %{hosts: ["x.example"]}, ctx, developer)
    assert {:ok, _} = run(:delete_system, %{system: "erp"}, ctx, developer)
  end

  for role <- [:log_viewer] do
    test "a #{role} key reads and cannot write", ctx do
      {:ok, _} = run(:create_system, %{name: "ERP", endpoints: ["api.erp.example"]}, ctx)
      reader = TestHelpers.member_with_key(ctx.tenant, unquote(role))

      assert {:ok, %{count: 1}} = run(:list_systems, %{}, ctx, reader)
      assert {:ok, %{key: "erp"}} = run(:get_system, %{system: "erp"}, ctx, reader)
      assert {:ok, _} = run(:list_unassigned_hosts, %{}, ctx, reader)

      for {action, args} <- [
            create_system: %{name: "X"},
            update_system: %{system: "erp", name: "Y"},
            delete_system: %{system: "erp"},
            add_system_endpoint: %{system: "erp", host_pattern: "b.erp.example"},
            dismiss_hosts: %{hosts: ["x.example"]},
            restore_hosts: %{hosts: ["x.example"]}
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = run(action, args, ctx, reader)
      end
    end
  end

  test "a tenant admin key whose user is only a log viewer cannot write", ctx do
    actor = TestHelpers.member_with_key(ctx.tenant, :log_viewer, :tenant_admin)
    assert {:error, %Ash.Error.Forbidden{}} = run(:create_system, %{name: "X"}, ctx, actor)
  end
end
