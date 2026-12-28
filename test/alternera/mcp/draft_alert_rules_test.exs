defmodule Alternera.Mcp.DraftAlertRulesTest do
  @moduledoc """
  `own_alert_rules` and `save_own_alert_rule` on a request's draft of a
  pipeline (`Alerts.DraftRules`): what they list and change there, for a
  developer and for the assistant, and that an assistant conversation on a
  request is sent there with a rule about a pipeline it changes.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Alerts.Settings
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.RequestWork
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Mcp.AlertTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    # The assistant is a super admin's in a tenant that has not turned it on.
    admin = TestHelpers.create_user(%{is_super_admin: true})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "Orders")
    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Fewer alerts", %{}, [])
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)

    ctx = %{tenant: tenant, admin: admin, pipeline: pipeline, request: request}
    {:ok, Map.put(ctx, :rule, rule!(ctx, pipeline))}
  end

  defp pipeline!(tenant, name) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: name,
      host_pattern: "#{String.downcase(name)}.example",
      implementation: [%{"id" => "up", "type" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp rule!(ctx, pipeline) do
    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "#{pipeline.name} fail",
        scope: :pipeline,
        ref: to_string(pipeline.id),
        ref_name: pipeline.name,
        amount: 3
      })

    rule
  end

  defp run(action, args, ctx, actor) do
    AlertTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp refused(action, args, ctx, actor) do
    {:error, error} = run(action, args, ctx, actor)
    Exception.message(error)
  end

  defp draft!(ctx), do: {:ok, _draft} = Drafts.take(ctx.request, ctx.pipeline.id, ctx.admin)

  defp in_draft(ctx, more),
    do: Map.merge(%{request: ctx.request.id, pipeline_id: "Orders"}, more)

  defp amounts(ctx) do
    {:ok, rules} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    Map.new(rules, &{&1.name, &1.amount})
  end

  # A conversation of the admin's on the request.
  defp assistant!(ctx) do
    {:ok, conversation} =
      Conversations.start(ctx.admin, ctx.tenant.id, intake_id: ctx.request.id)

    :ok = Conversations.put_page(conversation.id, ctx.request.id)
    key = %{role: :tenant_admin, tenant_id: ctx.tenant.id, conversation_id: conversation.id}
    %{ctx.admin | __metadata__: Map.put(ctx.admin.__metadata__ || %{}, :api_key, key)}
  end

  test "a developer changes, adds and removes a rule in the draft; the live one stays", ctx do
    draft!(ctx)
    developer = TestHelpers.member_with_key(ctx.tenant, :developer)

    assert {:ok, %{in: "request draft", rule: %{in_draft: "changed", changes: ["amount"]}}} =
             run(
               :save_own_alert_rule,
               in_draft(ctx, %{id: ctx.rule.id, amount: 9}),
               ctx,
               developer
             )

    assert {:ok, %{rule: %{id: new, in_draft: "new"}}} =
             run(
               :save_own_alert_rule,
               in_draft(ctx, %{
                 name: "Slow",
                 scope: "pipeline",
                 ref: ctx.pipeline.id,
                 answer: "slower",
                 slower_ms: 2000
               }),
               ctx,
               developer
             )

    assert {:ok, %{rules: [%{in_draft: "removed"}, %{id: ^new}], note: note}} =
             run(:own_alert_rules, in_draft(ctx, %{delete: ctx.rule.id}), ctx, developer)

    assert note =~ "tenant admin"
    assert amounts(ctx) == %{"Orders fail" => 3}

    # Without the request they are the live rules, a tenant admin's to change.
    assert {:ok, %{rules: [%{amount: _} = live]} = listed} =
             with(
               {:ok, %{rules: [rule]} = all} <- run(:own_alert_rules, %{}, ctx, developer),
               do: {:ok, %{all | rules: [Map.put(rule, :amount, rule.raised_when.amount)]}}
             )

    assert live.amount == 3
    refute Map.has_key?(listed, :in)
  end

  test "a request without a draft of the pipeline names the call that starts one", ctx do
    assert refused(
             :save_own_alert_rule,
             in_draft(ctx, %{id: ctx.rule.id, amount: 9}),
             ctx,
             TestHelpers.member_with_key(ctx.tenant, :developer)
           ) =~
             "create_pipeline_draft"
  end

  test "a rule on other calls is refused in the draft", ctx do
    draft!(ctx)

    text =
      refused(
        :save_own_alert_rule,
        in_draft(ctx, %{name: "All", scope: "all"}),
        ctx,
        TestHelpers.member_with_key(ctx.tenant, :developer)
      )

    assert text =~ "only the alert rules on the pipeline's own calls"
  end

  test "the assistant on a request is sent to the draft, and saves there", ctx do
    draft!(ctx)
    assistant = assistant!(ctx)

    text = refused(:save_own_alert_rule, %{id: ctx.rule.id, amount: 9}, ctx, assistant)
    assert text =~ "goes live with it"
    assert text =~ ctx.request.id

    assert refused(:own_alert_rules, %{delete: ctx.rule.id}, ctx, assistant) =~
             "Nothing was changed"

    assert amounts(ctx) == %{"Orders fail" => 3}

    assert {:ok, %{rule: %{in_draft: "changed"}}} =
             run(
               :save_own_alert_rule,
               in_draft(ctx, %{id: ctx.rule.id, amount: 9}),
               ctx,
               assistant
             )

    # A rule about a pipeline the request does not change is as before.
    other = rule!(ctx, pipeline!(ctx.tenant, "Stock"))
    assert {:ok, _} = run(:save_own_alert_rule, %{id: other.id, amount: 7}, ctx, assistant)
    assert amounts(ctx) == %{"Orders fail" => 3, "Stock fail" => 7}
  end

  test "asking for the pipeline itself does not let a rule past the draft", ctx do
    draft!(ctx)
    {:ok, work} = RequestWork.current(assistant!(ctx))

    assert RequestWork.refusal(work, "save_own_alert_rule", %{
             "id" => ctx.rule.id,
             "pipeline_itself" => true
           }) =~ "Nothing was changed"
  end
end
