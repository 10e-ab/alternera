defmodule AlterneraProxy.Testing.TestMatcherPrepareTest do
  @moduledoc """
  `TestMatcher.find_matching_test_with_mode/3`'s `prepare:` runs only when
  a test is evaluated: a host the no-match cache knows has no tests is
  answered from the request as it came, so `TestExecutor` strips a stamped
  request (`WireSecrets.unstamp_request/1`, which allocates) only where a
  test could match it.

  async: false — the host no-match cache is a global ETS table.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.TestMatcher

  defp request(host),
    do: %{method: "GET", host: host, path: "/x", url: "http://#{host}/x", headers: %{}}

  test "a tenant without tests never prepares a request" do
    tenant = create_tenant()
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    test_pid = self()

    prepare = fn request ->
      send(test_pid, :prepared)
      request
    end

    for _ <- 1..2 do
      assert {{:error, _}, :no_host_tests} =
               TestMatcher.find_matching_test_with_mode(request("none.example.com"), tenant.id,
                 prepare: prepare
               )
    end

    refute_received :prepared
  end

  test "a host a test names is prepared, and matched as prepared" do
    tenant = create_tenant()

    AlterneraProxy.Testing.Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "mock",
        type: :mock,
        enabled: true,
        priority: 100,
        host_pattern: "api.example.com",
        conditions: %{"0" => %{"type" => "header", "field" => "x-key", "value" => "plain"}},
        status_code: 200,
        response_text_body: "mocked"
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    stamped = Map.put(request("api.example.com"), :headers, %{"x-key" => "stamped"})
    test_pid = self()

    prepare = fn request ->
      send(test_pid, :prepared)
      Map.put(request, :headers, %{"x-key" => "plain"})
    end

    assert {{:ok, %{name: "mock"}, _info}, _mode} =
             TestMatcher.find_matching_test_with_mode(stamped, tenant.id, prepare: prepare)

    assert_received :prepared
  end

  test "without prepare: the request is evaluated as given" do
    tenant = create_tenant()

    assert {{:error, _}, :no_host_tests} =
             TestMatcher.find_matching_test_with_mode(request("plain.example.com"), tenant.id)
  end
end
