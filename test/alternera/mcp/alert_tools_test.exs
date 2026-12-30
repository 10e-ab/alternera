defmodule Alternera.Mcp.AlertToolsTest do
  @moduledoc """
  The alert MCP tools (plan 072 phase 6): raising an alert as the
  assistant or a key's user, listing and reading it, working on it
  (take, quiet, note, close, reopen), and the rules with a threshold
  changed.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Accounts.MemberName
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.AlertTools
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    {:ok, _erp} =
      Systems.create(tenant.id, Alternera.SystemActor.new(), %{key: "erp", name: "ERP"})

    {:ok, tenant: tenant, actor: actor}
  end

  defp run(action, args, ctx, actor \\ nil) do
    AlertTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp as_assistant(actor) do
    key = Map.put(actor.__metadata__.api_key, :conversation_id, Ecto.UUID.generate())
    Map.put(actor, :__metadata__, Map.put(actor.__metadata__, :api_key, key))
  end

  test "an alert is raised, raised again, listed and read", ctx do
    assistant = as_assistant(ctx.actor)

    assert {:ok, %{alert: "ALR-1", raised: :new, raised_by: %{kind: :assistant}}} =
             run(
               :raise_alert,
               %{about: ["erp"], title: "Invoices were not created", summary: "None since 02:00"},
               ctx,
               assistant
             )

    assert {:ok, %{alert: "ALR-1", raised: :again}} =
             run(:raise_alert, %{about: ["erp"], title: "Invoices were not created"}, ctx)

    assert {:error, error} = run(:raise_alert, %{about: ["nope"], title: "x"}, ctx)
    assert Exception.message(error) =~ "System not found"

    assert {:ok, %{count: 1, alerts: [%{about: [%{kind: "system", name: "ERP"}]}]}} =
             run(:list_alerts, %{state: "open", query: "invoices"}, ctx)

    assert {:ok, %{count: 0}} = run(:list_alerts, %{query: "orders"}, ctx)

    assert {:ok, %{events: events, before: []}} = run(:get_alert, %{alert: "ALR-1"}, ctx)
    assert Enum.map(events, & &1.kind) == [:raised, :again]
  end

  test "an alert is taken, kept quiet, noted, closed and opened again", ctx do
    {:ok, _} = run(:raise_alert, %{about: ["erp"], title: "Invoices were not created"}, ctx)

    assert {:ok, %{has_it: has_it, quiet_until: quiet}} =
             run(
               :update_alert,
               %{alert: "1", take: true, quiet_minutes: 30, note: "Asked the supplier"},
               ctx
             )

    assert has_it == MemberName.shown(ctx.actor)
    assert quiet

    assert {:ok, %{state: :over, ended_how: "Closed by hand: restarted"}} =
             run(:update_alert, %{alert: "ALR-1", close: "restarted"}, ctx)

    assert {:ok, %{state: :open}} = run(:update_alert, %{alert: "ALR-1", reopen: true}, ctx)
    assert {:error, _} = run(:update_alert, %{alert: "ALR-9", take: true}, ctx)
  end

  test "the rules are read, their numbers changed, a system made to differ and put back", ctx do
    assert {:ok, %{rules: rules}} = run(:alert_rules, %{}, ctx)
    assert length(rules) == 9

    assert {:ok, %{rules: rules}} =
             run(:alert_rules, %{rule: "slow", settings: %{"times" => 4}, urgency: "high"}, ctx)

    assert %{numbers: %{"times" => 4}, urgency: :high, when: text} =
             Enum.find(rules, &(&1.rule == "slow"))

    assert text =~ "4 times"

    assert {:ok, %{rules: rules}} =
             run(
               :alert_rules,
               %{
                 rule: "failing",
                 system: "erp",
                 system_settings: %{"share" => 50},
                 system_note: "Batch"
               },
               ctx
             )

    assert %{systems_that_differ: [%{system: "ERP", numbers: %{"share" => 50}, note: "Batch"}]} =
             Enum.find(rules, &(&1.rule == "failing"))

    assert {:ok, %{rules: rules}} =
             run(:alert_rules, %{rule: "failing", system: "erp", system_same: true}, ctx)

    assert %{systems_that_differ: []} = Enum.find(rules, &(&1.rule == "failing"))
    assert {:error, _} = run(:alert_rules, %{rule: "failing", settings: %{"share" => 500}}, ctx)
  end

  test "an own rule is written, changed, listed and deleted", ctx do
    assert {:ok, %{rule: %{id: id, name: "Stock 404s", system: "ERP"}}} =
             run(
               :save_own_alert_rule,
               %{
                 name: "Stock 404s",
                 system: "erp",
                 conditions: [
                   %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/stock"}
                 ],
                 compare: "more",
                 amount: 3,
                 unit: "calls",
                 answer: "status",
                 status: 404,
                 window: 10
               },
               ctx
             )

    assert {:ok, %{rule: %{id: ^id, raised_when: %{amount: 5}}}} =
             run(:save_own_alert_rule, %{id: id, amount: 5}, ctx)

    assert {:error, _} =
             run(
               :save_own_alert_rule,
               %{
                 name: "No status",
                 compare: "more",
                 amount: 1,
                 unit: "calls",
                 answer: "status",
                 window: 5
               },
               ctx
             )

    assert {:ok, %{rules: [%{id: ^id}]}} = run(:own_alert_rules, %{}, ctx)
    assert {:ok, %{rules: []}} = run(:own_alert_rules, %{delete: id}, ctx)
  end

  test "Solved before is searched, read and drafted, and drafts wait for a check", ctx do
    assistant = as_assistant(ctx.actor)

    {:ok, %{alert: "ALR-1"}} =
      run(:raise_alert, %{about: ["erp"], title: "Invoices were not created"}, ctx)

    {:ok, _} = run(:update_alert, %{alert: "ALR-1", close: "The run was started again"}, ctx)

    assert {:error, error} = run(:draft_solved_before, %{alert: "ALR-1"}, ctx, assistant)
    assert Exception.message(error) =~ "needs a title"

    assert {:ok,
            %{
              entry: "KB-1",
              state: :draft,
              drafted: true,
              system: %{key: "erp"},
              shows_on: ["Invoices were not created"]
            }} =
             run(
               :draft_solved_before,
               %{
                 alert: "ALR-1",
                 title: "Last night's invoices were not created",
                 todo: "Start the run again"
               },
               ctx,
               assistant
             )

    assert {:ok, %{count: 0}} = run(:search_solved_before, %{query: "invoices"}, ctx)

    assert {:ok, %{count: 1}} =
             run(:search_solved_before, %{query: "invoices", drafts: true}, ctx)

    assert {:error, error} =
             run(
               :draft_solved_before,
               %{entry: "KB-1", additions: [%{"section" => "nowhere", "text" => "x"}]},
               ctx,
               assistant
             )

    assert Exception.message(error) =~ "Each addition needs a section"

    assert {:ok, %{additions_waiting: 1}} =
             run(
               :draft_solved_before,
               %{
                 entry: "KB-1",
                 additions: [
                   %{
                     "section" => "why",
                     "text" => "The run stopped on a bad order",
                     "source" => "From the alert"
                   }
                 ]
               },
               ctx,
               assistant
             )

    assert {:ok, %{todo: "Start the run again", additions: [%{"section" => "why"}]}} =
             run(:get_solved_before, %{entry: "KB-1"}, ctx)

    # An alert shows published entries only, drafts or not asked for.
    assert {:ok, %{count: 0}} = run(:search_solved_before, %{alert: "ALR-1", drafts: true}, ctx)
  end
end
