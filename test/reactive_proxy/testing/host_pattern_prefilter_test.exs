defmodule ReactiveProxy.Testing.HostPatternPrefilterTest do
  @moduledoc """
  The interpreted matcher first asks whether any test could apply to the
  request's host. That pre-check read a host condition's "value", the API's
  key, while the editor stores the host under "pattern" with the wildcard
  operator — so a test whose only host-related condition came from the
  editor's Host Pattern was skipped before evaluation.
  """

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.{Test, TestMatcher}

  setup do
    tenant = create_tenant(%{name: "HostPrefilter #{System.unique_integer([:positive])}"})
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)
    {:ok, tenant: tenant}
  end

  defp create_mock(tenant, host_condition) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "host mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        response_text_body: "ok",
        conditions: %{"0" => host_condition}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp request(host) do
    %{
      method: "GET",
      path: "/api/users",
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  test "an editor-built Host Pattern condition reaches evaluation", %{tenant: tenant} do
    mock =
      create_mock(tenant, %{
        "type" => "host",
        "operator" => "matches",
        "pattern" => "api.example.com"
      })

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
  end

  test "a wildcard Host Pattern is honoured by the pre-check", %{tenant: tenant} do
    mock =
      create_mock(tenant, %{
        "type" => "host",
        "operator" => "matches",
        "pattern" => "*.example.com"
      })

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
    assert {:error, _} = TestMatcher.find_matching_test(request("api.example.org"), tenant.id)
  end

  test "an API-style host value still works", %{tenant: tenant} do
    mock =
      create_mock(tenant, %{
        "type" => "host",
        "operator" => "equals",
        "value" => "api.example.com"
      })

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request("api.example.com"), tenant.id)

    assert id == mock.id
  end
end
