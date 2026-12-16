defmodule Alternera.Testing.TestMatcherNoMatchBoundTest do
  @moduledoc """
  The host no-match cache is keyed by the host the client asked for. A
  tenant whose tests name a host pattern (a glob other than `*.suffix`, a
  regex) cached a verdict for every new host, with no bound, until its next
  test write: a client sending a fresh host name per request grew the table
  without end. A tenant now keeps at most `max_no_match_hosts/0` of them.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Ecto.Query, only: [from: 2]

  alias Alternera.Testing.TestMatcher

  defp request(host),
    do: %{method: "GET", host: host, path: "/x", url: "http://#{host}/x", headers: %{}}

  defp cached_rows(tenant_id) do
    :ets.select_count(:test_no_match_cache, [
      {{{:"$1", :_, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
    ])
  end

  test "a tenant keeps a bounded number of no-match hosts" do
    tenant = create_tenant()

    Alternera.Testing.Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "mock",
        type: :mock,
        enabled: true,
        priority: 100,
        host_pattern: "api.example.com",
        conditions: %{},
        status_code: 200,
        response_text_body: "mocked"
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    # The Host field takes only a host, `*.suffix` or any host since it was
    # restricted; a glob is what a row stored before that holds, and the
    # pattern tier is where a miss is cached.
    {1, _} =
      from(t in "tests", where: t.tenant_id == type(^tenant.id, :binary_id))
      |> Alternera.Repo.update_all(set: [host_pattern: "api-*.example.com"])

    :ok = TestMatcher.invalidate_for_tenant(tenant.id)
    cap = TestMatcher.max_no_match_hosts()

    for n <- 1..(cap + 50) do
      assert {{:error, _}, _mode} =
               TestMatcher.find_matching_test_with_mode(request("h#{n}.other.test"), tenant.id)
    end

    # The entries plus the count row.
    rows = cached_rows(tenant.id)
    assert rows == cap + 1

    # Past the bound the answer is still computed, just not kept.
    assert {{:error, _}, _} =
             TestMatcher.find_matching_test_with_mode(request("past.other.test"), tenant.id)

    assert cached_rows(tenant.id) == rows

    :ok = TestMatcher.invalidate_for_tenant(tenant.id)
    assert cached_rows(tenant.id) == 0

    TestMatcher.find_matching_test_with_mode(request("again.other.test"), tenant.id)
    assert cached_rows(tenant.id) == 2
  end
end
