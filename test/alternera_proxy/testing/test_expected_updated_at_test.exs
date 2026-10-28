defmodule AlterneraProxy.Testing.TestExpectedUpdatedAtTest do
  @moduledoc """
  The `expected_updated_at` stale-write guard on `Testing.Test`'s `:update`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Errors.StaleTest
  alias AlterneraProxy.Testing.Test

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant, rec: create_test(tenant, nil)}
  end

  defp create_test(tenant, actor) do
    opts = [tenant: tenant.id] ++ if(actor, do: [actor: actor], else: [authorize?: false])

    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "t",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        response_text_body: "{}",
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      },
      opts
    )
    |> Ash.create!()
  end

  defp update_test(test, tenant, params) do
    test
    |> Ash.Changeset.for_update(:update, params, actor: SystemActor.new(), tenant: tenant.id)
    |> Ash.update()
  end

  test "an equal expected_updated_at lets the update through", %{tenant: t, rec: test} do
    assert {:ok, %{name: "q"}} =
             update_test(test, t, %{name: "q", expected_updated_at: test.updated_at})
  end

  test "an older expected_updated_at is refused with the current one", %{tenant: t, rec: test} do
    {:ok, changed} = update_test(test, t, %{name: "q"})
    stale = DateTime.add(changed.updated_at, -5, :second)

    assert {:error, %Ash.Error.Invalid{errors: [%StaleTest{field: :expected_updated_at} = error]}} =
             update_test(changed, t, %{name: "r", expected_updated_at: stale})

    assert error.updated_at == DateTime.to_iso8601(changed.updated_at)
    assert error.by == "someone"
    assert Exception.message(error) =~ "after you read it"
  end

  test "the refusal names the author of the latest version", %{tenant: t} do
    user = TestHelpers.create_user(%{current_tenant_id: t.id})
    test = create_test(t, user)
    stale = DateTime.add(test.updated_at, -5, :second)

    assert {:error, %Ash.Error.Invalid{errors: [error]}} =
             update_test(test, t, %{name: "x", expected_updated_at: stale})

    # The name first; the email only for a user without one.
    assert error.by == if(user.name in [nil, ""], do: to_string(user.email), else: user.name)
  end

  test "without it nothing is checked", %{tenant: t, rec: test} do
    {:ok, changed} = update_test(test, t, %{name: "q"})
    assert {:ok, %{name: "r"}} = update_test(changed, t, %{name: "r"})
  end
end
