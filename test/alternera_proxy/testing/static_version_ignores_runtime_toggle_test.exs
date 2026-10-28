defmodule AlterneraProxy.Testing.StaticVersionIgnoresRuntimeToggleTest do
  @moduledoc """
  A version compiled with `runtime_toggling: false` is documented, and warned
  about in the UI, as ignoring enable/disable toggles until a recompile — the
  whole point of the mode is that no runtime state is consulted at match time.

  The generated module honors that: it emits no `test_enabled?/3` call. But
  `TestsRuntime` used to apply the enabled-state overlay itself on top of every
  compiled match, static or not, so disabling a test from the UI took effect
  immediately against a static version. Modules now declare whether they handle
  the overlay themselves through `runtime_toggling?/0`, and the wrapper only
  steps in for modules compiled before that existed.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{Test, TestsCompiler, TestsRuntime, TestsStorage}

  setup do
    tenant = create_tenant(%{name: "StaticToggle #{System.unique_integer([:positive])}"})

    {:ok, test} =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "static mock",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "0" => %{
              "type" => "url",
              "operator" => "starts_with",
              "value" => "https://static.example.com/",
              "enabled" => true
            }
          },
          status_code: 200
        },
        authorize?: false
      )
      |> Ash.create(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, test_record: test}
  end

  defp compile_and_activate(tenant, test, runtime_toggling) do
    compiled = %{
      "id" => test.id,
      "name" => test.name,
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [
        %{
          "type" => "url",
          "operator" => "starts_with",
          "pattern" => "https://static.example.com/"
        }
      ],
      "status_code" => 200,
      "response_text_body" => "ok"
    }

    {:ok, result} =
      TestsCompiler.compile_tests(tenant.id, [compiled],
        version: 1,
        test_type: :mock,
        runtime_toggling: runtime_toggling
      )

    :ok =
      TestsStorage.store_bytecode(
        tenant.id,
        1,
        result.module_name,
        result.bytecode,
        nil,
        result.metadata
      )

    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)
    result.module_name
  end

  defp request do
    %{
      method: "GET",
      path: "/languages",
      host: "static.example.com",
      headers: %{},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  test "a static version keeps matching after a runtime disable", %{
    tenant: tenant,
    test_record: test
  } do
    compile_and_activate(tenant, test, false)

    assert {:ok, _data, _info} = TestsRuntime.execute_mock_match(tenant.id, request())

    :ok = TestsRuntime.set_test_enabled(tenant.id, test.id, false)
    refute TestsRuntime.test_enabled?(tenant.id, test.id, true)

    assert {:ok, _data, _info} = TestsRuntime.execute_mock_match(tenant.id, request()),
           "a static version must ignore the runtime toggle until it is recompiled"
  end

  test "a runtime-toggling version still honors a runtime disable", %{
    tenant: tenant,
    test_record: test
  } do
    compile_and_activate(tenant, test, true)

    assert {:ok, _data, _info} = TestsRuntime.execute_mock_match(tenant.id, request())

    :ok = TestsRuntime.set_test_enabled(tenant.id, test.id, false)

    assert {:error, :no_match} = TestsRuntime.execute_mock_match(tenant.id, request())
  end

  test "the mode is readable off the compiled module", %{tenant: tenant, test_record: test} do
    module_name = compile_and_activate(tenant, test, false)

    assert function_exported?(module_name, :runtime_toggling?, 0)
    refute module_name.runtime_toggling?()
  end
end
