defmodule AlterneraProxy.Testing.BodyConditionNeedsOtherConditionTest do
  @moduledoc """
  A mock/spy `Test` whose ENABLED conditions include a body condition
  (`request_body`, `request_body_json`, `request_body_xml`) must also carry
  at least one enabled non-body condition — otherwise the proxy would have
  to buffer every request's body for the tenant just to evaluate this one
  test. See `AlterneraProxy.Testing.Validations.BodyConditionNeedsOtherCondition`.

  The validation runs on create, and on update only when `:conditions` is
  changing or `:enabled` is changing to `true` — so a stored body-only test
  (planted directly, bypassing the validation, the way a pre-existing row
  would look after this feature shipped) can still be renamed or disabled.
  """

  use AlterneraProxy.DataCase, async: true

  import Ecto.Query
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.Test

  setup do
    {:ok, tenant: create_tenant(%{name: "Tenant #{System.unique_integer([:positive])}"})}
  end

  defp body_condition,
    do: %{"type" => "request_body_json", "operator" => "contains", "value" => "x"}

  defp method_condition, do: %{"type" => "method", "operator" => "equals", "value" => "POST"}

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Test #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          status_code: 200
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  # Plants a row directly via SQL, bypassing the validation — models a test
  # that predates this feature (or was grandfathered by the accompanying
  # data migration that disables it).
  defp plant_body_only_test!(tenant, opts) do
    enabled = Keyword.get(opts, :enabled, false)

    test =
      create_test(tenant, %{
        enabled: true,
        conditions: %{"0" => method_condition()}
      })
      |> elem(1)

    from(t in "tests", where: t.id == type(^test.id, :binary_id))
    |> Repo.update_all(
      set: [
        conditions: %{"0" => body_condition()},
        enabled: enabled
      ]
    )

    Ash.reload!(test, authorize?: false, tenant: tenant.id)
  end

  describe "create" do
    test "body-only conditions are refused", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               create_test(tenant, %{conditions: %{"0" => body_condition()}})

      assert Enum.any?(error.errors, &(&1.field == :conditions))
    end

    test "a body condition plus a method condition is accepted", %{tenant: tenant} do
      assert {:ok, test} =
               create_test(tenant, %{
                 conditions: %{"0" => method_condition(), "1" => body_condition()}
               })

      assert test.conditions |> Map.values() |> length() == 2
    end

    test "body-only is accepted when the other condition is disabled but the body condition is also disabled",
         %{tenant: tenant} do
      # Neither condition is enabled — nothing for the validation to flag,
      # since an all-disabled condition set has no enabled body condition.
      assert {:ok, _test} =
               create_test(tenant, %{
                 conditions: %{
                   "0" => Map.put(body_condition(), "enabled", false)
                 }
               })
    end

    test "body-only where the other condition is disabled is refused", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               create_test(tenant, %{
                 conditions: %{
                   "0" => Map.put(method_condition(), "enabled", false),
                   "1" => body_condition()
                 }
               })

      assert Enum.any?(error.errors, &(&1.field == :conditions))
    end

    test "a spy is refused the same way a mock is", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               create_test(tenant, %{type: :spy, conditions: %{"0" => body_condition()}})

      assert Enum.any?(error.errors, &(&1.field == :conditions))
    end

    test "a probe is exempt", %{tenant: tenant} do
      assert {:ok, _test} =
               create_test(tenant, %{
                 type: :probe,
                 target_url: "https://example.com",
                 conditions: %{"0" => body_condition()}
               })
    end
  end

  describe "update — grandfathered body-only test" do
    test "renaming a stored body-only test still works", %{tenant: tenant} do
      test = plant_body_only_test!(tenant, enabled: true)

      assert {:ok, updated} =
               test
               |> Ash.Changeset.for_update(:update, %{name: "Renamed"}, authorize?: false)
               |> Ash.update(authorize?: false, tenant: tenant.id)

      assert updated.name == "Renamed"
    end

    test "disabling a stored body-only test still works", %{tenant: tenant} do
      test = plant_body_only_test!(tenant, enabled: true)

      assert {:ok, updated} =
               test
               |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
               |> Ash.update(authorize?: false, tenant: tenant.id)

      refute updated.enabled
    end

    test "enabling a stored body-only test is refused", %{tenant: tenant} do
      test = plant_body_only_test!(tenant, enabled: false)

      assert {:error, %Ash.Error.Invalid{} = error} =
               test
               |> Ash.Changeset.for_update(:update, %{enabled: true}, authorize?: false)
               |> Ash.update(authorize?: false, tenant: tenant.id)

      assert Enum.any?(error.errors, &(&1.field == :conditions))
    end

    test "writing different body-only conditions is still refused", %{tenant: tenant} do
      test = plant_body_only_test!(tenant, enabled: true)

      # A genuinely different value from the planted one, so Ash records an
      # actual change on `:conditions` (an update that resubmits the exact
      # stored value is a no-op change and would not exercise the validation
      # at all — see `relevant_change?/1`).
      still_body_only = %{"0" => Map.put(body_condition(), "operator", "not_contains")}

      assert {:error, %Ash.Error.Invalid{} = error} =
               test
               |> Ash.Changeset.for_update(
                 :update,
                 %{conditions: still_body_only},
                 authorize?: false
               )
               |> Ash.update(authorize?: false, tenant: tenant.id)

      assert Enum.any?(error.errors, &(&1.field == :conditions))
    end
  end
end
