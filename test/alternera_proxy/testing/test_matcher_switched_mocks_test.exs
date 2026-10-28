defmodule AlterneraProxy.Testing.TestMatcherSwitchedMocksTest do
  @moduledoc """
  The mocks that also answer a request a pipeline answers itself
  (`answer_over_pipeline`, spec 067 FR-057): `TestMatcher.switched_mocks?/1`,
  the ETS flag the codecs read before every pipeline answer, and
  `TestMatcher.find_switched_mock/3`, the lookup restricted to them.

  async: false — the enabled-test cache is a global ETS table.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMatcher

  defp request(path \\ "/maintenance"),
    do: %{
      method: "GET",
      host: "e067.test",
      path: path,
      url: "http://e067.test#{path}",
      headers: %{}
    }

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "mock",
          type: :mock,
          enabled: true,
          priority: 100,
          host_pattern: "e067.test",
          conditions: %{
            "0" => %{"type" => "path", "operator" => "equals", "value" => "/maintenance"}
          },
          status_code: 200,
          response_text_body: ~s({"ok":1})
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
    |> tap(fn _ -> TestMatcher.invalidate_test_list_cache(tenant.id) end)
  end

  defp update_test(tenant, test, attrs) do
    test
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update!(authorize?: false, tenant: tenant.id)
    |> tap(fn _ -> TestMatcher.invalidate_test_list_cache(tenant.id) end)
  end

  describe "switched_mocks?/1" do
    test "false for no tenant and for a tenant without switched mocks" do
      tenant = create_tenant()
      refute TestMatcher.switched_mocks?(nil)
      refute TestMatcher.switched_mocks?(tenant.id)

      create_test(tenant, %{})
      refute TestMatcher.switched_mocks?(tenant.id)
    end

    test "true once an enabled mock has the switch, false again when it is turned off" do
      tenant = create_tenant()
      mock = create_test(tenant, %{answer_over_pipeline: true})
      assert TestMatcher.switched_mocks?(tenant.id)

      update_test(tenant, mock, %{answer_over_pipeline: false})
      refute TestMatcher.switched_mocks?(tenant.id)
    end

    test "a disabled switched mock does not count" do
      tenant = create_tenant()
      create_test(tenant, %{answer_over_pipeline: true, enabled: false})
      refute TestMatcher.switched_mocks?(tenant.id)
    end

    test "the flag is kept until the tenant's caches are invalidated" do
      tenant = create_tenant()
      refute TestMatcher.switched_mocks?(tenant.id)

      # Written behind the cache's back: the cached flag stands.
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "late",
          type: :mock,
          enabled: true,
          answer_over_pipeline: true,
          conditions: %{},
          status_code: 200
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      :ets.insert(:test_list_cache, {{:switched, tenant.id}, false})
      refute TestMatcher.switched_mocks?(tenant.id)

      TestMatcher.invalidate_for_tenant(tenant.id)
      assert TestMatcher.switched_mocks?(tenant.id)
    end
  end

  describe "find_switched_mock/3" do
    test "matches only mocks with the switch on" do
      tenant = create_tenant()
      create_test(tenant, %{name: "plain", priority: 1})
      assert {:error, :no_match} = TestMatcher.find_switched_mock(request(), tenant.id)

      create_test(tenant, %{name: "switched", priority: 200, answer_over_pipeline: true})

      assert {:ok, %{name: "switched"}, %{match_type: :conditions}} =
               TestMatcher.find_switched_mock(request(), tenant.id)
    end

    test "the mock's conditions and host still decide" do
      tenant = create_tenant()
      create_test(tenant, %{answer_over_pipeline: true})

      assert {:error, :no_match} = TestMatcher.find_switched_mock(request("/other"), tenant.id)

      assert {:error, :no_match} =
               TestMatcher.find_switched_mock(
                 %{request() | host: "other.test", url: "http://other.test/maintenance"},
                 tenant.id
               )
    end

    test "priority orders the switched mocks" do
      tenant = create_tenant()
      create_test(tenant, %{name: "second", priority: 20, answer_over_pipeline: true})
      create_test(tenant, %{name: "first", priority: 10, answer_over_pipeline: true})

      assert {:ok, %{name: "first"}, _} = TestMatcher.find_switched_mock(request(), tenant.id)
    end

    test "no tenant matches nothing" do
      assert {:error, :no_match} = TestMatcher.find_switched_mock(request(), nil)
    end
  end
end
