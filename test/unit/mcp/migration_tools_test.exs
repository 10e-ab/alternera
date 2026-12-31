defmodule Alternera.Mcp.MigrationToolsTest do
  @moduledoc """
  The migration tools (`Mcp.MigrationTools`): what they answer, what they refuse
  and who may call them, and the card the assistant's user sees for a switch and a
  decision (`Assistant.MigrationCard`). Comparing itself is
  `MigrationComparisonTest`'s, holding a pipeline `MigrationUnitTest`'s.
  """
  use Alternera.DataCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  import Alternera.TestHelpers, only: [create_tenant: 0, member_with_key: 2]

  alias Alternera.Assistant.MigrationCard
  alias Alternera.Mcp.MigrationTools
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange

  setup do
    tenant = create_tenant()
    host = "old-#{System.unique_integer([:positive])}.example.com"

    ctx = %{
      tenant: tenant,
      actor: member!(tenant, :developer),
      host: host,
      site: create_reverse_site!(tenant, hostname: host, upstream_port: 9)
    }

    Map.put(ctx, :pipeline, pipeline!(ctx, 200))
  end

  # In the tenant, as `CachedApiKeyAuth` puts a key's user: sites are read by it.
  defp member!(tenant, role),
    do: %{member_with_key(tenant, role) | current_tenant_id: tenant.id}

  defp pipeline!(ctx, status) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Orders (new)",
      enabled: true,
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{
            "status" => status,
            "content_type" => "application/json",
            "body" => ~s({"state":"NEW"})
          }
        }
      ]
    })
  end

  defp update_pipeline!(ctx, attrs) do
    Pipeline
    |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp request!(ctx) do
    at = DateTime.add(DateTime.utc_now(), -60, :second)

    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      reverse_site_id: ctx.site.id,
      correlation_id: "order-1",
      direction: :reverse,
      method: "GET",
      url: "https://#{ctx.host}/orders/1",
      status_code: 200,
      request_headers: %{},
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_text_body: ~s({"state":"OLD"}),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: at,
      responded_at: at
    })
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7.from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp call(ctx, tool, args \\ %{}, actor \\ nil) do
    MigrationTools
    |> Ash.ActionInput.for_action(tool, args,
      actor: actor || ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  defp message({:error, error}), do: Exception.message(error)

  defp create!(ctx, args \\ %{}) do
    {:ok, migration} =
      call(
        ctx,
        :create_migration,
        Map.merge(%{name: "Orders", sites: [ctx.host], pipeline: "orders (new)"}, args)
      )

    migration
  end

  defp compared!(ctx) do
    request!(ctx)
    create!(ctx)
    {:ok, _on} = call(ctx, :update_migration, %{migration: "Orders", compare: %{"live" => true}})
    {:ok, compared} = call(ctx, :compare_migration, %{migration: "Orders"})
    compared
  end

  test "a migration is made by names, listed and changed", ctx do
    assert %{name: "Orders", pipeline: %{name: "Orders (new)"}, environments: [live]} =
             create!(ctx, %{conditions: [%{"type" => "method", "value" => "GET"}]})

    assert %{environment: "Live (default)", answers: "old_platform", compare: false} = live
    assert live.host == ctx.host
    refute Map.has_key?(live, :switch_blocked)

    assert {:ok, %{migrations: [%{name: "Orders"}]} = listed} = call(ctx, :list_migrations)
    assert {:ok, _json} = Jason.encode(listed)

    # Without the migration it would answer clients at once.
    without = %{migration: "Orders", pipeline: ""}
    assert message(call(ctx, :update_migration, without)) =~ "Switch the pipeline"
    update_pipeline!(ctx, %{enabled: false})

    assert {:ok, %{name: "Orders 2", conditions: [%{"value" => "GET"}]} = changed} =
             call(ctx, :update_migration, %{migration: "orders", name: "Orders 2", pipeline: ""})

    refute Map.has_key?(changed, :pipeline)
    assert changed.next == "Add the new pipeline."
  end

  test "what is not there is refused by name, and nothing is written", ctx do
    args = %{name: "Orders", sites: ["nowhere.example.com"]}
    assert message(call(ctx, :create_migration, args)) =~ "nowhere.example.com"

    args = %{name: "Orders", sites: [ctx.host], pipeline: "Nothing"}
    assert message(call(ctx, :create_migration, args)) =~ "Nothing"
    assert {:ok, %{migrations: []}} = call(ctx, :list_migrations)

    both = %{name: "Orders", sites: [ctx.host], request: Ecto.UUID.generate(), spec: "A spec"}
    assert message(call(ctx, :create_migration, both)) =~ "not to both"

    assert message(call(ctx, :get_migration, %{migration: "Orders"})) =~ "No migration"
    create!(ctx)

    assert message(call(ctx, :get_migration, %{migration: "Orders", environment: "QA"})) =~
             "it is in Live (default)"

    assert message(call(ctx, :compare_migration, %{migration: "Orders"})) =~ "Compare is off"

    for compare <- [%{"QA" => true}, %{"live" => "yes"}] do
      assert {:error, _} =
               call(ctx, :update_migration, %{migration: "Orders", compare: compare})
    end

    assert {:ok, _by_host} =
             call(ctx, :get_migration, %{migration: "Orders", environment: ctx.host})
  end

  test "a comparison answers what is new, and get_migration the values", ctx do
    assert %{new_differences: [new], environments: [live]} = compared!(ctx)
    assert live.comparison =~ "1 of 1"
    refute Map.has_key?(new, :old)

    assert {:ok, %{differences: [found]} = migration} =
             call(ctx, :get_migration, %{migration: "Orders", environment: "Live"})

    assert found.id == new.id
    assert %{old: ~s("OLD"), new: ~s("NEW"), status: :open} = found
    assert found.requests == ["Live (default): 1 of 1 request"]
    assert is_binary(found.example)
    assert {:ok, _json} = Jason.encode(migration)

    # Again: nothing new.
    assert {:ok, %{new_differences: []}} = call(ctx, :compare_migration, %{migration: "Orders"})

    reader = member!(ctx.tenant, :log_viewer)
    args = %{migration: "Orders"}
    assert {:ok, %{differences: [read]}} = call(ctx, :get_migration, args, reader)
    refute Map.has_key?(read, :old)
  end

  test "differences are decided together, or none is", ctx do
    %{new_differences: [%{id: id}]} = compared!(ctx)
    decide = &%{migration: "Orders", decisions: &1}

    refused = [
      %{"difference" => id, "decision" => "accepted"},
      %{"difference" => Ecto.UUID.generate(), "decision" => "ignored"}
    ]

    assert message(call(ctx, :decide_migration_differences, decide.(refused))) =~
             "Nothing was decided"

    assert message(
             call(
               ctx,
               :decide_migration_differences,
               decide.([%{"difference" => id, "decision" => "fixed"}])
             )
           ) =~ "accepted, ignored or open"

    assert {:ok, %{open_differences: 1}} = call(ctx, :get_migration, %{migration: "Orders"})

    accept = decide.([%{"difference" => id, "decision" => "accepted"}])
    assert {:ok, %{open_differences: 0}} = call(ctx, :decide_migration_differences, accept)

    assert {:ok, %{differences: [%{status: :accepted, decided_at: %DateTime{}}]}} =
             call(ctx, :get_migration, %{migration: "Orders", status: :accepted})
  end

  test "a failure is decided only with the user's word", ctx do
    update_pipeline!(ctx, %{implementation: pipeline_failing(ctx)})
    %{new_differences: new} = compared!(ctx)
    failed = Enum.find(new, &(&1.outcome == :failed))
    decisions = [%{"difference" => failed.id, "decision" => "accepted"}]
    args = %{migration: "Orders", decisions: decisions}

    assert message(call(ctx, :decide_migration_differences, args)) =~ "confirm_failure"

    assert {_title, "clients get the failing answer", %{content: content}} =
             MigrationCard.details(ctx.tenant.id, "decide_migration_differences", %{
               "migration" => "Orders",
               "decisions" => decisions,
               "confirm_failure" => true
             })

    assert content =~ "Status 200 → 502"
    assert content =~ "fails here"

    assert {:ok, _migration} =
             call(ctx, :decide_migration_differences, Map.put(args, :confirm_failure, true))
  end

  defp pipeline_failing(ctx) do
    [step] = ctx.pipeline.implementation
    [put_in(step, ["settings", "status"], 502)]
  end

  test "what blocks a switch is said first, and then it switches, back and is done", ctx do
    create!(ctx)
    update_pipeline!(ctx, %{enabled: false})
    switch = &call(ctx, :switch_migration, %{migration: "Orders", environment: "Live", to: &1})

    assert {:ok,
            %{environments: [%{switch_blocked: "switch the pipeline Orders (new) on first"}]}} =
             call(ctx, :get_migration, %{migration: "Orders"})

    asked = %{"migration" => "Orders", "environment" => "Live", "to" => "new_pipeline"}
    refusal = &MigrationCard.refusal(ctx.tenant.id, "switch_migration", &1)
    assert refusal.(asked) =~ "To switch Live (default), switch the pipeline Orders (new) on"
    assert refusal.(%{asked | "to" => "done"}) == nil
    assert refusal.(%{asked | "migration" => "None"}) == nil

    refused = message(switch.(:new_pipeline))
    assert refused =~ "Switch the pipeline Orders (new) on first."
    refute refused =~ "Invalid value"

    update_pipeline!(ctx, %{enabled: true})
    assert refusal.(asked) == nil
    assert message(switch.(:old_platform)) =~ "answers in Live (default) already"
    assert {:ok, %{environments: [%{answers: "new_pipeline"}]}} = switch.(:new_pipeline)
    assert {:ok, %{environments: [%{done: true}]}} = switch.(:done)
    assert {:ok, %{environments: [live]}} = switch.(:old_platform)
    assert live.answers == "old_platform"
    refute Map.has_key?(live, :done)
  end

  test "the card of a switch names the pipeline, the host and what is open", ctx do
    compared!(ctx)
    args = %{"migration" => "Orders", "environment" => "Live", "to" => "new_pipeline"}

    assert {title, target, %{content: content}} =
             MigrationCard.details(ctx.tenant.id, "switch_migration", args)

    assert title == "Switch Orders to the new pipeline in Live (default)"
    assert target =~ "Orders (new)"
    assert target =~ ctx.host
    assert content =~ "Differences still open: 1."
    assert content =~ "sends copies"

    for changed <- [%{"environment" => "QA"}, %{"to" => "x"}, %{"migration" => "None"}] do
      assert MigrationCard.details(ctx.tenant.id, "switch_migration", Map.merge(args, changed)) ==
               nil
    end
  end

  test "the cards of a comparison and a change name the migration, not its id", ctx do
    %{id: id} = create!(ctx)
    details = &MigrationCard.details(ctx.tenant.id, &1, Map.put(&2, "migration", id))

    assert {"Compare Orders", "in Live (default)", nil} = details.("compare_migration", %{})
    assert details.("compare_migration", %{"environment" => "QA"}) == nil

    assert {"Change Orders", target, nil} =
             details.("update_migration", %{"compare" => %{"Live" => true}})

    assert target == ~s(compare: {"Live":true})

    switch = %{migration: "Orders", environment: "Live", to: :new_pipeline}
    compare_on = %{migration: "Orders", compare: %{"Live" => true}}
    assert {:ok, _compared} = call(ctx, :update_migration, compare_on)
    assert {:ok, _switched} = call(ctx, :switch_migration, switch)
    assert {_title, _target, %{content: content}} = details.("compare_migration", %{})
    assert content =~ "to the old platform, from #{ctx.host}"
  end

  test "a viewer reads and changes nothing", ctx do
    create!(ctx)
    reader = member!(ctx.tenant, :log_viewer)
    assert {:ok, %{migrations: [_one]}} = call(ctx, :list_migrations, %{}, reader)

    for {tool, args} <- [
          create_migration: %{name: "More", sites: [ctx.host]},
          update_migration: %{name: "More"},
          compare_migration: %{},
          decide_migration_differences: %{decisions: [%{}]},
          switch_migration: %{environment: "Live", to: :new_pipeline}
        ] do
      args = Map.put_new(args, :migration, "Orders") |> only(tool)
      assert {:error, %Ash.Error.Forbidden{}} = call(ctx, tool, args, reader)
    end
  end

  defp only(args, :create_migration), do: Map.delete(args, :migration)
  defp only(args, _tool), do: args

  test "another tenant's migration is not found", ctx do
    created = create!(ctx)
    other = create_tenant()
    ctx = %{ctx | tenant: other, actor: member!(other, :developer)}
    assert message(call(ctx, :get_migration, %{migration: created.id})) =~ "No migration"
  end
end
