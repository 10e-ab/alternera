defmodule ReactiveProxy.Pipelines.BodyConditionNarrowingTest do
  # A rule with a body condition must narrow its head, with another condition
  # or a host pattern naming one host: a rule that can match every request
  # would have the body of every request with one read before rules run.
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Pipelines.Pipeline

  @body %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
  @path %{"type" => "path", "operator" => "equals", "pattern" => "/orders"}

  setup do
    {:ok, tenant_id: ReactiveProxy.TestHelpers.create_tenant().id}
  end

  defp create(tenant_id, host_pattern, conditions) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        name: "rule #{System.unique_integer([:positive])}",
        host_pattern: host_pattern,
        priority: 50,
        conditions: conditions
      },
      authorize?: false,
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end

  defp update_pipeline(rule, tenant_id, attrs) do
    rule
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false, tenant: tenant_id)
    |> Ash.update(tenant: tenant_id)
  end

  test "a body condition alone under a wildcard host is refused", %{tenant_id: tenant_id} do
    assert {:error, error} = create(tenant_id, "*", [@body])
    assert Exception.message(error) =~ "a body condition needs another condition"

    assert {:error, _} = create(tenant_id, "*.example.com", [@body])
    assert {:error, _} = create(tenant_id, "^api\\..*", [@body])
  end

  test "a body condition with another condition is accepted", %{tenant_id: tenant_id} do
    assert {:ok, _} = create(tenant_id, "*", [@path, @body])
  end

  test "a body condition alone under one host is accepted", %{tenant_id: tenant_id} do
    assert {:ok, _} = create(tenant_id, "api.example.com", [@body])
  end

  test "widening the host of a body-only rule is refused", %{tenant_id: tenant_id} do
    {:ok, rule} = create(tenant_id, "api.example.com", [@body])

    assert {:error, _} = update_pipeline(rule, tenant_id, %{host_pattern: "*"})
    assert {:ok, _} = update_pipeline(rule, tenant_id, %{name: "renamed"})
  end
end
