defmodule Alternera.Alerts.ReleaseCheckTest do
  @moduledoc """
  What a release does to the alert rules of the environment it goes live in
  (`Alerts.ReleaseCheck`): a rule on the calls a pipeline makes is matched
  against the pipeline's Request steps before and after, and says "will
  match no call", "keeps matching" or "cannot tell"; Also watch widens it so
  that it matches both; a Raise an alert step the release changes raises
  differently; rules of another environment, turned off or about other
  pipelines are not checked.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Alerts.ReleaseCheck
  alias Alternera.Landscape.Systems

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    %{tenant: tenant, erp: erp}
  end

  defp request(id, method, url),
    do: %{"id" => id, "plugin" => "request", "settings" => %{"method" => method, "url" => url}}

  defp pipeline(revision, steps, extra \\ %{}) do
    Map.merge(
      %{
        id: "11111111-1111-1111-1111-111111111111",
        name: "orders-to-erp",
        revision: revision,
        host_pattern: "shop.example",
        private: false,
        conditions: [],
        before: [],
        implementation: steps,
        after: [],
        on_error: []
      },
      extra
    )
  end

  defp rule(ctx, extra) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        name: "Orders are slow into the ERP",
        enabled: true,
        environment_id: nil,
        scope: :system,
        system_id: ctx.erp.id,
        ref: nil,
        made_by: "11111111-1111-1111-1111-111111111111",
        conditions: [
          %{"type" => "path", "operator" => "equals", "pattern" => "/salesorders"},
          %{"type" => "method", "value" => ["POST"]}
        ]
      },
      Map.new(extra)
    )
  end

  defp check(ctx, old, new, rules),
    do: ReleaseCheck.check(ctx.tenant.id, nil, [old], [new], rules)

  test "a step that calls another path: will match no call, and Also watch makes it keep matching",
       ctx do
    old = pipeline(1, [request("erp", "POST", "https://api.erp.example/salesorders")])
    new = pipeline(2, [request("erp", "POST", "https://api.erp.example/v2/salesorders")])
    rule = rule(ctx, [])

    assert %{findings: [finding], untouched: 0} = check(ctx, old, new, [rule])
    assert finding.mark == :no_call
    assert finding.now == "The step erp: POST /salesorders"
    assert finding.after == "The step calls POST /v2/salesorders"
    assert finding.steps == ["erp"]
    assert %{label: "Also watch /v2/salesorders", conditions: widened} = finding.also_watch
    assert ReleaseCheck.needing_a_look(%{findings: [finding]}) == 1

    assert %{findings: [%{mark: :keeps}]} = check(ctx, old, new, [%{rule | conditions: widened}])

    # The widened rule still matches the call made before the release.
    assert %{findings: []} =
             check(ctx, old, old |> Map.put(:revision, 3), [%{rule | conditions: widened}])
  end

  test "a removed step: will match no call, with nothing to widen", ctx do
    old = pipeline(1, [request("erp", "POST", "https://api.erp.example/salesorders")])
    new = pipeline(2, [])

    assert %{findings: [finding]} = check(ctx, old, new, [rule(ctx, [])])
    assert finding.mark == :no_call
    assert finding.after == "The step is removed"
    assert finding.also_watch == nil
  end

  test "a step that changes but still matches: keeps matching", ctx do
    old = pipeline(1, [request("erp", "POST", "https://api.erp.example/salesorders")])

    new =
      pipeline(2, [
        put_in(
          request("erp", "POST", "https://api.erp.example/salesorders")["settings"]["timeout_ms"],
          5000
        )
      ])

    assert %{findings: [%{mark: :keeps}]} = check(ctx, old, new, [rule(ctx, [])])
  end

  test "a path with a part only known at run time: cannot tell, not a guess", ctx do
    rule =
      rule(ctx,
        conditions: [
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}/status"}
        ]
      )

    old =
      pipeline(1, [request("erp", "PUT", "https://api.erp.example/orders/${input.id}/status")])

    new = pipeline(2, [request("erp", "PUT", "https://api.erp.example/orders/${input.id}/state")])

    assert %{findings: [%{mark: :cannot_tell}]} = check(ctx, old, new, [rule])

    # A prefix the rule's path cannot begin with is a certain no.
    moved = pipeline(2, [request("erp", "PUT", "https://api.erp.example/carts/${input.id}")])
    assert %{findings: [%{mark: :no_call}]} = check(ctx, old, moved, [rule])
  end

  test "a host from a variable the environment does not define: cannot tell", ctx do
    old = pipeline(1, [request("erp", "POST", "{{ERP_HOST}}/salesorders")])
    new = pipeline(2, [request("erp", "POST", "{{ERP_HOST}}/v2/salesorders")])

    assert %{findings: [%{mark: :cannot_tell}]} = check(ctx, old, new, [rule(ctx, [])])
  end

  test "a pipeline applied to the system's own calls keeps them coming: cannot tell", ctx do
    old =
      pipeline(1, [request("erp", "POST", "https://api.erp.example/salesorders")], %{
        host_pattern: "api.erp.example"
      })

    new = pipeline(2, [], %{host_pattern: "api.erp.example"})

    assert %{findings: [%{mark: :cannot_tell}]} = check(ctx, old, new, [rule(ctx, [])])
  end

  test "a pipeline the release no longer has", ctx do
    old = pipeline(1, [request("erp", "POST", "https://api.erp.example/salesorders")])

    assert %{findings: [%{mark: :no_call, after: "The release no longer has the pipeline"}]} =
             ReleaseCheck.check(ctx.tenant.id, nil, [old], [], [rule(ctx, [])])

    all_calls =
      rule(ctx, scope: :pipeline, ref: old.id, made_by: nil, system_id: nil, conditions: [])

    assert %{findings: [%{mark: :no_call}]} =
             ReleaseCheck.check(ctx.tenant.id, nil, [old], [], [all_calls])
  end

  test "a changed Raise an alert step raises differently and is part of the release", ctx do
    raise_step = fn closes ->
      %{
        "id" => "orders-not-reaching",
        "plugin" => "raise_alert",
        "settings" => %{"title" => "Orders are not reaching the ERP", "closes_when" => closes}
      }
    end

    old = pipeline(1, [raise_step.("after three failures")])
    new = pipeline(2, [raise_step.("after five failures")])

    assert %{findings: [finding]} = check(ctx, old, new, [])
    assert finding.kind == :step
    assert finding.mark == :raises_differently
    assert finding.after == "closes when: after three failures → after five failures"
    assert ReleaseCheck.needing_a_look(%{findings: [finding]}) == 0
  end

  test "rules of another environment, turned off or untouched are not findings", ctx do
    old =
      pipeline(1, [
        request("erp", "POST", "https://api.erp.example/salesorders"),
        request("other", "GET", "https://api.erp.example/stock")
      ])

    new =
      pipeline(2, [
        request("erp", "POST", "https://api.erp.example/v2/salesorders"),
        request("other", "GET", "https://api.erp.example/stock")
      ])

    elsewhere = rule(ctx, environment_id: Ecto.UUID.generate())
    off = rule(ctx, enabled: false)

    untouched =
      rule(ctx, conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/stock"}])

    other_pipeline = rule(ctx, made_by: Ecto.UUID.generate())

    assert %{findings: [], untouched: 1} =
             check(ctx, old, new, [elsewhere, off, untouched, other_pipeline])
  end

  test "watchers counts the rules on each step of a pipeline", ctx do
    old = pipeline(1, [request("erp", "POST", "https://api.erp.example/salesorders")])
    new = pipeline(2, [])
    check = check(ctx, old, new, [rule(ctx, []), rule(ctx, name: "Another")])

    assert ReleaseCheck.watchers(check, old.id) == %{"erp" => 2}
  end
end
