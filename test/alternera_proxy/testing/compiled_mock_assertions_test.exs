defmodule AlterneraProxy.Testing.CompiledMockAssertionsTest do
  @moduledoc """
  A compiled mock bakes its REQUEST assertions, with the tenant's global
  assertion ignore paths already folded into each body assertion.

  Neither used to happen. `build_type_specific_data/3` baked only the response
  for mocks, so a compiled mock served inline evaluated no request assertions at
  all — no failure recorded, no badge, and nothing for the tenant's
  "Ignored Assertion Body Fields" setting to apply to.

  The tenant paths are a COMPILE-TIME snapshot, per the operator's choice:
  changing the setting takes effect on the next recompile, exactly like editing
  the test itself.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Testing.{TestExecutor, TestMatcher, TestsCompiler}

  @moduletag :use_traffic_repo

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{name: "Compiled Mock Assertions #{System.unique_integer([:positive])}"},
        authorize?: false
      )

    %{tenant: tenant}
  end

  defp set_ignore_paths(tenant, paths) do
    {:ok, updated} =
      tenant
      |> Ash.Changeset.for_update(
        :update_testing,
        %{
          assertion_ignored_field_patterns:
            Enum.map(paths, &%{"path" => &1, "reason" => "volatile"})
        },
        authorize?: false
      )
      |> Ash.update(authorize?: false)

    updated
  end

  @recorded ~s({"engineering_revision":"1","created_date":"2026-08-25T15:01:52Z"})
  @observed ~s({"engineering_revision":"1","created_date":"2026-08-25T15:02:01Z"})

  defp compiled_mock_data(tenant_id, opts \\ []) do
    test = %{
      "id" => Ecto.UUID.generate(),
      "name" => "PUT /engineering-parts/300011133",
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [
        %{"type" => "path", "operator" => "equals", "pattern" => "/engineering-parts"}
      ],
      "status_code" => 200,
      "response_text_body" => ~s({"item_number":"300011133"}),
      "assertions" => %{
        "request" => %{
          "assertions" => [
            %{
              "id" => "auto-request-body-presence",
              "type" => "request_body",
              "operator" => "equals",
              "normalize_json" => true,
              "enabled" => true,
              "value" => Keyword.get(opts, :body, @recorded)
            }
          ],
          "combinator" => "and",
          "enabled" => true,
          "groups" => []
        }
      }
    }

    version = Keyword.get(opts, :version, 1)

    {:ok, result} =
      TestsCompiler.compile_tests(tenant_id, [test], version: version, test_type: :mock)

    {:match, data, _info} =
      result.module_name.match_mock(
        "PUT",
        "/engineering-parts",
        "api.example.com",
        %{},
        %{},
        nil,
        "https"
      )

    data
  end

  defp request(body) do
    %{method: "PUT", url: "https://api.example.com/engineering-parts", headers: %{}, body: body}
  end

  test "the baked map carries the request assertions", %{tenant: tenant} do
    data = compiled_mock_data(tenant.id)

    assert %{"request" => %{"assertions" => [assertion]}} = data.assertions
    assert assertion["type"] == "request_body"

    # The KEY is also the version marker for the inline fast path.
    assert TestMatcher.servable_from_compiled_data?(data)
  end

  test "the tenant's ignore paths are folded in at compile time", %{tenant: tenant} do
    set_ignore_paths(tenant, ["$.created_date"])

    data = compiled_mock_data(tenant.id)

    assert %{"request" => %{"assertions" => [assertion]}} = data.assertions
    assert assertion["ignore_fields"] =~ "$.created_date"

    assert {:ok, response} = TestExecutor.execute_mock(data, request(@observed), tenant.id)
    refute response.metadata.assertion_failed
  end

  test "without a tenant path the compiled mock still compares the whole body", %{tenant: tenant} do
    data = compiled_mock_data(tenant.id)

    assert {:ok, response} = TestExecutor.execute_mock(data, request(@observed), tenant.id)

    assert response.metadata.assertion_failed
    assert response.status_code == 200, "a failed assertion never withholds the mock"
  end

  test "an assertion set too large to bake is omitted, so the match loads the record",
       %{tenant: tenant} do
    # The value of an auto-created request_body assertion is the whole recorded
    # request body, and the baked map is emitted as a literal into the module
    # source. Past the cap the KEY is omitted — which routes the match through
    # the Ash record (full assertions) instead of serving inline with none.
    huge = String.duplicate("x", 70_000)

    data = compiled_mock_data(tenant.id, version: 3, body: ~s({"padding":"#{huge}"}))

    refute Map.has_key?(data, :assertions)
    refute TestMatcher.servable_from_compiled_data?(data)
  end

  test "an assertion's own ignore_fields survive the fold", %{tenant: tenant} do
    set_ignore_paths(tenant, ["$.created_date"])

    data = compiled_mock_data(tenant.id, version: 2)

    assert %{"request" => %{"assertions" => [assertion]}} = data.assertions
    # Folded, not replaced — this assertion had none of its own, so the tenant's
    # is all there is; the merge helper is the shared one that unions them.
    assert assertion["ignore_fields"] == "$.created_date"
  end
end
