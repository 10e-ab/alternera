defmodule AlterneraProxy.Search.QueryBuilderOrTermsTest do
  @moduledoc """
  A `|` inside an advanced `contains` / `not_contains` value separates
  alternatives, as it does in the simple form's boxes. The split happens in
  the tree walker (`QueryBuilder.apply_single_condition/3`) ahead of every
  catalogue, so the HTTP exchange catalogue's URL, header-scan and string
  handlers are exercised here and the other catalogues in their own tests.
  """

  use AlterneraProxy.DataCase, async: true

  import Ash.Query
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    rows = [
      {"login", %{request_headers: %{"x-marker" => "alpha"}, auth_method: "basic"}},
      {"logout", %{request_headers: %{"x-marker" => "beta"}, auth_method: "reverse_site"}},
      {"home", %{request_headers: %{"x-marker" => "gamma"}}}
    ]

    for {slug, extra} <- rows do
      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            method: "GET",
            url: "https://example.com/#{slug}",
            status_code: 200,
            requested_at: DateTime.utc_now(),
            response_time_us: 1_000,
            client_ip: "127.0.0.1"
          },
          extra
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  test "contains matches a row holding either term", %{tenant: tenant} do
    assert matching(tenant, "url", "contains", "login|logout") == ["login", "logout"]
    assert matching(tenant, "headers", "contains", "alpha|gamma") == ["home", "login"]
    assert matching(tenant, "auth_method", "contains", "basic|reverse") == ["login", "logout"]
  end

  test "terms are trimmed and blanks dropped", %{tenant: tenant} do
    assert matching(tenant, "url", "contains", " login | logout ") == ["login", "logout"]
    assert matching(tenant, "url", "contains", "login||home|") == ["home", "login"]
  end

  test "a value with one term keeps its bar and takes the single-term path", %{tenant: tenant} do
    # `login|` yields one term, so the value is matched as typed: no path
    # holds a literal bar.
    assert matching(tenant, "url", "contains", "login|") == []
    assert matching(tenant, "url", "not_contains", "login|") == ["home", "login", "logout"]
  end

  test "not_contains excludes a row holding either term", %{tenant: tenant} do
    assert matching(tenant, "url", "not_contains", "login|logout") == ["home"]
    assert matching(tenant, "headers", "not_contains", "alpha|gamma") == ["logout"]
  end

  # `not (a or b)` is NULL for a NULL column, so the row without an auth
  # method goes too — the single-term negation keeps it.
  test "a negated bar value drops the rows where the field is empty", %{tenant: tenant} do
    assert matching(tenant, "auth_method", "not_contains", "basic") == ["home", "logout"]
    assert matching(tenant, "auth_method", "not_contains", "basic|reverse") == []
  end

  test "the row's NOT toggle negates, and cancels a not_contains", %{tenant: tenant} do
    assert matching(tenant, "url", "contains", "login|logout", true) == ["home"]
    assert matching(tenant, "url", "not_contains", "login|logout", true) == ["login", "logout"]
  end

  test "a bar value ANDs with the other conditions of its group", %{tenant: tenant} do
    conditions = [
      condition("url", "contains", "login|logout|home"),
      condition("headers", "contains", "beta|gamma")
    ]

    assert run(tenant, %{"combinator" => "and", "conditions" => conditions}) ==
             ["home", "logout"]

    assert run(tenant, %{"combinator" => "or", "conditions" => conditions}) ==
             ["home", "login", "logout"]
  end

  defp matching(tenant, field, operator, value, not_flag \\ false) do
    run(tenant, %{
      "combinator" => "and",
      "conditions" => [condition(field, operator, value, not_flag)]
    })
  end

  defp condition(field, operator, value, not_flag \\ false) do
    %{
      "field" => field,
      "operator" => operator,
      "value" => value,
      "enabled" => true,
      "not" => not_flag
    }
  end

  # Every traffic read must carry an id bound; an hour back covers the rows
  # the setup just wrote.
  defp run(tenant, structure) do
    # The bar split itself, over the stored values: the masked forms are
    # MaskedSearch's to test.
    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), structure)

    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    built
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end
end
