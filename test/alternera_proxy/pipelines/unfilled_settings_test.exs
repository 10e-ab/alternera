defmodule AlterneraProxy.Pipelines.UnfilledSettingsTest do
  @moduledoc """
  The save warning for a step that leaves a required configurable setting
  empty with no Configuration step to fill it (`Pipelines.UnfilledSettings`),
  through `Pipelines.Validation` as the editor and the MCP tools reach it.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "type" => "continue"}
  @upstream %{"id" => "upstream", "type" => "upstream"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp limit(extra \\ %{}),
    do:
      Map.merge(
        %{"id" => "limit", "plugin" => "rate_limit", "settings" => %{"key" => "${client_ip}"}},
        extra
      )

  defp config(values),
    do: %{
      "id" => "defaults",
      "plugin" => "configuration",
      "settings" => %{"plugins" => %{"rate_limit" => values}}
    }

  defp validate(t, before) do
    Validation.validate(
      %{
        name: "orders",
        host_pattern: "api.shop.example",
        before: before,
        implementation: [@upstream]
      },
      tenant_id: t
    )
  end

  defp unfilled(result), do: Enum.filter(result.warnings, &(&1 =~ "not_configured"))

  test "a step leaving required settings empty is warned about, one setting each", %{
    tenant_id: t
  } do
    assert [requests, per_seconds] = t |> validate([limit()]) |> unfilled()
    assert requests =~ "Step limit: leaves requests empty"
    assert requests =~ "plugins.rate_limit.requests"
    assert per_seconds =~ "plugins.rate_limit.per_seconds"
  end

  test "a Configuration step of the pipeline that sets them silences it", %{tenant_id: t} do
    assert [] =
             t
             |> validate([config(%{"requests" => 10, "per_seconds" => 60}), limit()])
             |> unfilled()
  end

  # `Runner.Fill` never fills a step from a later Configuration step.
  test "a Configuration step of the pipeline after the step does not count", %{tenant_id: t} do
    assert [_requests, _per_seconds] =
             t
             |> validate([limit(), config(%{"requests" => 10, "per_seconds" => 60})])
             |> unfilled()
  end

  test "a pipeline around it counts, and only for what it sets", %{tenant_id: t} do
    insert_pipeline(%{
      tenant_id: t,
      name: "tenant defaults",
      host_pattern: "*",
      priority: 1,
      before: [config(%{"requests" => 100})],
      implementation: [@continue],
      after: []
    })

    assert [per_seconds] = t |> validate([limit()]) |> unfilled()
    assert per_seconds =~ "plugins.rate_limit.per_seconds"
  end

  # A callee runs where the calling step is: a Configuration step of the
  # caller after it has not run yet, and an Async run passes nothing on.
  test "a calling pipeline counts only what it sets before the call", %{tenant_id: t} do
    both = config(%{"requests" => 10, "per_seconds" => 60})

    # The pipeline being checked, stored so that callers can name it.
    orders =
      insert_pipeline(%{
        tenant_id: t,
        name: "orders",
        host_pattern: "orders.stored.example",
        implementation: [@upstream],
        before: [],
        after: []
      })

    ref = %{"pipeline_id" => to_string(orders.id)}
    call = %{"id" => "call", "plugin" => "call", "settings" => ref}
    async = %{"id" => "bg", "type" => "async", "settings" => ref}
    answer = %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 204}}

    caller = fn name, steps ->
      insert_pipeline(%{
        tenant_id: t,
        name: name,
        host_pattern: "#{name}.example",
        implementation: steps,
        before: [],
        after: []
      })
    end

    check = fn ->
      %{before: [limit()]}
      |> Validation.validate(tenant_id: t, pipeline: orders)
      |> unfilled()
    end

    caller.("after-call", [call, both, answer])
    assert [_requests, _per_seconds] = check.()

    caller.("before-async", [both, async, answer])
    assert [_requests, _per_seconds] = check.()

    caller.("before-call", [both, call, answer])
    assert [] = check.()
  end

  defp branch_on(header, steps),
    do: %{
      "when" => [%{"type" => "header", "name" => header, "operator" => "equals", "value" => "1"}],
      "steps" => steps
    }

  defp choice(id, branches, otherwise),
    do: %{"id" => id, "type" => "choice", "branches" => branches, "otherwise" => otherwise}

  # One branch of a Choice never runs before another.
  test "a Configuration step in another branch does not count", %{tenant_id: t} do
    both = config(%{"requests" => 10, "per_seconds" => 60})

    assert [_requests, _per_seconds] =
             t
             |> validate([choice("pick", [branch_on("x-a", [both])], [limit()])])
             |> unfilled()

    # After the Choice, either branch may have run.
    assert [] =
             t
             |> validate([choice("pick", [branch_on("x-a", [both])], []), limit()])
             |> unfilled()
  end

  # A pipeline that calls it from inside an inline Async, or from one
  # branch of a Choice, counts only what can run before that call.
  test "a calling pipeline's Async and branches are scopes of their own", %{tenant_id: t} do
    both = config(%{"requests" => 10, "per_seconds" => 60})

    orders =
      insert_pipeline(%{
        tenant_id: t,
        name: "orders",
        host_pattern: "orders.stored.example",
        implementation: [@upstream],
        before: [],
        after: []
      })

    call = %{
      "id" => "call",
      "plugin" => "call",
      "settings" => %{"pipeline_id" => to_string(orders.id)}
    }

    answer = %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 204}}

    caller = fn name, steps ->
      insert_pipeline(%{
        tenant_id: t,
        name: name,
        host_pattern: "#{name}.example",
        implementation: steps,
        before: [],
        after: []
      })
    end

    check = fn ->
      %{before: [limit()]}
      |> Validation.validate(tenant_id: t, pipeline: orders)
      |> unfilled()
    end

    inline_async = fn steps ->
      %{"id" => "bg", "type" => "async", "settings" => %{}, "steps" => steps}
    end

    first = caller.("outside-async", [both, inline_async.([call]), answer])
    assert [_requests, _per_seconds] = check.()

    Ash.destroy!(first, authorize?: false, tenant: t)
    second = caller.("other-branch", [choice("pick", [branch_on("x-a", [both])], [call]), answer])
    assert [_requests, _per_seconds] = check.()

    Ash.destroy!(second, authorize?: false, tenant: t)
    caller.("inside-async", [inline_async.([both, call]), answer])
    assert [] = check.()
  end

  test "a disabled step, and a step that sets its own, are not warned about", %{tenant_id: t} do
    assert [] = t |> validate([limit(%{"enabled" => false})]) |> unfilled()

    own =
      limit(%{
        "settings" => %{"key" => "${client_ip}", "requests" => 5, "per_seconds" => 1}
      })

    assert [] = t |> validate([own]) |> unfilled()
  end

  test "a disabled Configuration step fills nothing", %{tenant_id: t} do
    disabled = Map.put(config(%{"requests" => 10, "per_seconds" => 60}), "enabled", false)
    assert [_requests, _per_seconds] = t |> validate([disabled, limit()]) |> unfilled()
  end
end
