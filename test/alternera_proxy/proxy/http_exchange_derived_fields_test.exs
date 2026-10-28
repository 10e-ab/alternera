defmodule AlterneraProxy.Proxy.HttpExchangeDerivedFieldsTest do
  @moduledoc """
  `pipelines_applied`, `test_executed` and `user_agent` are calculations of
  `Proxy.HttpExchange`, derived from `applied_pipeline_ids`,
  `executed_test_id` and `request_headers`. They were columns that copied
  those; the search fields, saved searches and the API still read them by
  name.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Proxy.HttpExchange

  @derived [:pipelines_applied, :test_executed, :user_agent]

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp derived(tenant, attrs) do
    exchange = ListFixtures.create_http_exchange(tenant, attrs)

    Ash.get!(HttpExchange, exchange.id, tenant: tenant.id, authorize?: false, load: @derived)
  end

  test "pipelines_applied follows applied_pipeline_ids", %{tenant: tenant} do
    assert derived(tenant, %{applied_pipeline_ids: [Ecto.UUID.generate()]}).pipelines_applied ==
             true

    assert derived(tenant, %{applied_pipeline_ids: []}).pipelines_applied == false
    assert derived(tenant, %{}).pipelines_applied == false
  end

  test "test_executed follows executed_test_id", %{tenant: tenant} do
    assert derived(tenant, %{executed_test_id: Ecto.UUID.generate()}).test_executed == true
    assert derived(tenant, %{}).test_executed == false
  end

  test "user_agent is the user-agent header in any capitalisation", %{tenant: tenant} do
    for key <- ["user-agent", "User-Agent", "USER-AGENT"] do
      assert derived(tenant, %{request_headers: %{key => "curl/8.4.0", "accept" => "*/*"}}).user_agent ==
               "curl/8.4.0"
    end
  end

  # More than 32 keys, so the map iterates in hash order, not sorted.
  test "two spellings: the calculation and user_agent/1 answer the same one", %{tenant: tenant} do
    headers =
      Map.new(1..40, &{"x-filler-#{&1}", "v"})
      |> Map.merge(%{"user-agent" => "lower", "User-Agent" => "title", "USER-AGENT" => "upper"})

    # "USER-AGENT" sorts first byte by byte.
    assert HttpExchange.user_agent(headers) == "upper"
    assert derived(tenant, %{request_headers: headers}).user_agent == "upper"
  end

  test "user_agent/1 is nil without the header or without headers" do
    assert HttpExchange.user_agent(%{"accept" => "*/*"}) == nil
    assert HttpExchange.user_agent(nil) == nil
  end

  test "user_agent is nil when the request had none", %{tenant: tenant} do
    assert derived(tenant, %{request_headers: %{"accept" => "*/*"}}).user_agent == nil
    assert derived(tenant, %{request_headers: %{}}).user_agent == nil
  end

  test "the calculations filter in the database like columns", %{tenant: tenant} do
    require Ash.Query

    applied =
      ListFixtures.create_http_exchange(tenant, %{applied_pipeline_ids: [Ecto.UUID.generate()]})

    plain = ListFixtures.create_http_exchange(tenant, %{})

    ids = fn filter_query ->
      filter_query
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> Enum.map(& &1.id)
    end

    both = [applied.id, plain.id]

    only_applied =
      HttpExchange
      |> Ash.Query.filter(id in ^both and pipelines_applied == true)
      |> then(ids)

    assert only_applied == [applied.id]

    only_agent =
      HttpExchange
      |> Ash.Query.filter(id in ^both and user_agent == "test-client")
      |> then(ids)

    assert Enum.sort(only_agent) == Enum.sort(both)
  end
end
