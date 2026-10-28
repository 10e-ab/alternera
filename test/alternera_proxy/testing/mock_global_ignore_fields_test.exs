defmodule AlterneraProxy.Testing.MockGlobalIgnoreFieldsTest do
  @moduledoc """
  The tenant's "Ignored Assertion Body Fields (JSON Paths)" setting must apply
  to a MOCK's request-body assertions.

  It didn't. Spies and probes evaluate through `Assertions.Evaluator`, which
  folds the tenant paths in via `:global_ignore_fields`; a mock's request
  assertions are evaluated by `TestExecutor.evaluate_request_assertions/3`,
  a separate mini-evaluator that never saw them. So the setting did nothing for
  exactly the assertions it was bought for — the auto-created request-body ones
  that pin a timestamp regenerated on every call. The failure-review modal even
  said "passes now", because THAT recomputes with the global paths applied.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.TestExecutor

  @moduletag :use_traffic_repo

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{name: "Mock Global Ignore #{System.unique_integer([:positive])}"},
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

    SettingsCache.update_tenant_settings_sync(tenant.id, updated)
    updated
  end

  defp mock(_tenant, expected_body) do
    %{
      id: Ecto.UUID.generate(),
      name: "PUT /engineering-parts/300011133",
      type: :mock,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"item_number":"300011133"}),
      assertions: %{
        "request" => %{
          "assertions" => [
            %{
              "id" => "auto-request-body-presence",
              "type" => "request_body",
              "operator" => "equals",
              "normalize_json" => true,
              "enabled" => true,
              "value" => expected_body
            }
          ],
          "combinator" => "and",
          "enabled" => true,
          "groups" => []
        }
      }
    }
  end

  defp request(body) do
    %{method: "PUT", url: "https://api.example.com/x", headers: %{}, body: body}
  end

  @recorded ~s({"engineering_revision":"1","created_date":"2026-08-25T15:01:52Z"})
  @observed ~s({"engineering_revision":"1","created_date":"2026-08-25T15:02:01Z"})

  test "a tenant ignore path settles a mock's request-body assertion", %{tenant: tenant} do
    set_ignore_paths(tenant, ["$.created_date"])

    assert {:ok, response} =
             TestExecutor.execute_mock(mock(tenant, @recorded), request(@observed), tenant.id)

    refute response.metadata.assertion_failed,
           "the tenant's ignored path must drop created_date from BOTH sides"
  end

  test "without the tenant path the same request still fails", %{tenant: tenant} do
    set_ignore_paths(tenant, [])

    assert {:ok, response} =
             TestExecutor.execute_mock(mock(tenant, @recorded), request(@observed), tenant.id)

    assert response.metadata.assertion_failed
  end

  test "a path the tenant did not list is still compared", %{tenant: tenant} do
    set_ignore_paths(tenant, ["$.correlation_id"])

    assert {:ok, response} =
             TestExecutor.execute_mock(mock(tenant, @recorded), request(@observed), tenant.id)

    assert response.metadata.assertion_failed,
           "ignoring one field must not disable the comparison wholesale"
  end

  test "the assertion's own ignore_fields are extended, not replaced", %{tenant: tenant} do
    set_ignore_paths(tenant, ["$.created_date"])

    test_def =
      tenant
      |> mock(~s({"engineering_revision":"1","created_date":"a","trace":"t1"}))
      |> put_in(
        [:assertions, "request", "assertions"],
        [
          %{
            "id" => "auto-request-body-presence",
            "type" => "request_body",
            "operator" => "equals",
            "normalize_json" => true,
            "enabled" => true,
            "ignore_fields" => "$.trace",
            "value" => ~s({"engineering_revision":"1","created_date":"a","trace":"t1"})
          }
        ]
      )

    body = ~s({"engineering_revision":"1","created_date":"b","trace":"t2"})

    assert {:ok, response} = TestExecutor.execute_mock(test_def, request(body), tenant.id)

    refute response.metadata.assertion_failed,
           "both the test's own path and the tenant's must be stripped"
  end
end
