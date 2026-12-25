defmodule Alternera.Search.QueryBuilderExchangeColumnsTest do
  @moduledoc """
  The exchange columns that became advanced-search fields in the field-coverage
  pass: trailers, time to first byte, retry count, the delivered/advertised
  byte pair, the three booleans, the reverse site id, ALPN and the auth pair.

  Each is a picker entry plus a dispatch to a handler that already existed,
  except **Trailers**, which runs the Headers handlers over the two trailer
  maps — so the assertions go through the database for that one.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Search.QueryBuilder

  @site_a "0199b000-0000-7000-8000-0000000000aa"
  @site_b "0199b000-0000-7000-8000-0000000000bb"

  setup do
    tenant = create_tenant()

    rows = [
      {"plain", %{}},
      {"trailered",
       %{
         request_headers: %{"x-not-a-trailer" => "1"},
         request_trailing_headers: %{"X-Checksum" => "abc123"},
         response_trailing_headers: %{"grpc-status" => "0"}
       }},
      {"slow-first-byte",
       %{first_byte_response_time_us: 2_500_000, retry_count: 2, alpn_protocol: "h2"}},
      {"short-delivery",
       %{
         response_delivered_bytes: 100,
         response_advertised_bytes: 5_000,
         test_assertion_failed: true,
         protocol_negotiated: true,
         http2_multiplexed: true
       }},
      {"site-a", %{direction: :reverse, reverse_site_id: @site_a, auth_method: "reverse_site"}},
      {"site-b",
       %{direction: :reverse, reverse_site_id: @site_b, auth_method: "basic", auth_ip: "10.0.0.9"}}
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

  @all ~w(plain short-delivery site-a site-b slow-first-byte trailered)

  defp matching(tenant, field, operator, value, not_flag \\ false) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{
          "field" => field,
          "operator" => operator,
          "value" => value,
          "enabled" => true,
          "not" => not_flag
        }
      ]
    }

    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), query)

    built
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  test "every new field is offered by the picker and passes validation" do
    fields = QueryBuilder.supported_fields()

    for field <-
          ~w(trailers first_byte_response_time_us retry_count response_delivered_bytes
             response_advertised_bytes test_assertion_failed protocol_negotiated
             http2_multiplexed reverse_site_id alpn_protocol auth_method auth_ip) do
      assert Map.has_key?(fields, field), "#{field} missing from the picker"

      assert {:ok, :valid} =
               QueryBuilder.validate_query(%{
                 "combinator" => "and",
                 "conditions" => [
                   %{"field" => field, "operator" => "eq", "value" => "1"}
                 ]
               })
    end
  end

  describe "trailers" do
    test "contains scans both trailer maps and nothing else", %{tenant: tenant} do
      assert matching(tenant, "trailers", "contains", "abc123") == ["trailered"]
      assert matching(tenant, "trailers", "contains", "grpc-status") == ["trailered"]
      assert matching(tenant, "trailers", "contains", "x-not-a-trailer") == []
      assert matching(tenant, "headers", "contains", "abc123") == []
      # A row without trailers holds no match either.
      assert matching(tenant, "trailers", "not_contains", "abc123") == @all -- ["trailered"]
    end

    test "eq takes a key and value, key alone for presence", %{tenant: tenant} do
      assert matching(tenant, "trailers", "eq", %{"key" => "x-checksum", "value" => "abc123"}) ==
               ["trailered"]

      assert matching(tenant, "trailers", "eq", %{"key" => "X-CHECKSUM", "value" => ""}) ==
               ["trailered"]

      assert matching(tenant, "trailers", "not_eq", %{"key" => "x-checksum", "value" => ""}) ==
               @all -- ["trailered"]
    end
  end

  describe "numbers" do
    test "time to first byte is in milliseconds", %{tenant: tenant} do
      assert matching(tenant, "first_byte_response_time_us", "gte", "2000") == ["slow-first-byte"]
      assert matching(tenant, "first_byte_response_time_us", "gte", "3000") == []
    end

    test "retry count and the byte pair", %{tenant: tenant} do
      assert matching(tenant, "retry_count", "gt", "0") == ["slow-first-byte"]
      assert matching(tenant, "response_delivered_bytes", "lt", "5000") == ["short-delivery"]
      assert matching(tenant, "response_advertised_bytes", "eq", "5000") == ["short-delivery"]
    end
  end

  describe "booleans" do
    test "true finds the flagged row, false keeps the NULL ones", %{tenant: tenant} do
      assert matching(tenant, "test_assertion_failed", "eq", "true") == ["short-delivery"]
      assert matching(tenant, "protocol_negotiated", "eq", "true") == ["short-delivery"]
      assert matching(tenant, "http2_multiplexed", "eq", "true") == ["short-delivery"]

      assert matching(tenant, "test_assertion_failed", "eq", "false") ==
               @all -- ["short-delivery"]
    end
  end

  describe "strings and ids" do
    test "reverse site id tells two sites apart", %{tenant: tenant} do
      assert matching(tenant, "reverse_site_id", "eq", @site_a) == ["site-a"]
      assert matching(tenant, "reverse_site_id", "contains", "0000bb") == ["site-b"]
    end

    test "alpn, auth method and auth ip", %{tenant: tenant} do
      assert matching(tenant, "alpn_protocol", "eq", "h2") == ["slow-first-byte"]
      assert matching(tenant, "auth_method", "eq", "reverse_site") == ["site-a"]
      assert matching(tenant, "auth_method", "contains", "basic") == ["site-b"]
      assert matching(tenant, "auth_ip", "eq", "10.0.0.9") == ["site-b"]
    end

    # All four columns are NULL on most rows (a forward exchange has no
    # reverse site, a plaintext one no ALPN token), and `NULL != x` is NULL in
    # SQL, so a negation without a null guard would drop exactly the rows the
    # user is asking for. Every negative operator keeps them.
    test "not equals and does not contain keep the rows that have no value", %{tenant: tenant} do
      assert matching(tenant, "reverse_site_id", "not_eq", @site_a) == @all -- ["site-a"]
      assert matching(tenant, "reverse_site_id", "not_contains", "0000bb") == @all -- ["site-b"]
      assert matching(tenant, "alpn_protocol", "not_eq", "h2") == @all -- ["slow-first-byte"]
      assert matching(tenant, "auth_method", "not_contains", "basic") == @all -- ["site-b"]
      assert matching(tenant, "auth_ip", "not_eq", "10.0.0.9") == @all -- ["site-b"]
    end

    test "the row's NOT toggle on a positive operator is the same null-safe negation", %{
      tenant: tenant
    } do
      assert matching(tenant, "reverse_site_id", "eq", @site_a, true) == @all -- ["site-a"]

      assert matching(tenant, "alpn_protocol", "contains", "h2", true) ==
               @all -- ["slow-first-byte"]

      # Double negation cancels out.
      assert matching(tenant, "auth_ip", "not_eq", "10.0.0.9", true) == ["site-b"]
    end

    # The URL `contains` handler is the catalogue's own (path-only), not
    # `FieldOps.apply_string_field/5`; it used to negate on
    # `not_contains OR toggle`, so the toggle could not cancel the operator
    # as it does on every other string field. It goes through
    # `FieldOps.negated?/2` now.
    test "the NOT toggle on url does-not-contain cancels out like every other field", %{
      tenant: tenant
    } do
      assert matching(tenant, "url", "contains", "site-") == ["site-a", "site-b"]
      assert matching(tenant, "url", "not_contains", "site-") == @all -- ["site-a", "site-b"]
      assert matching(tenant, "url", "contains", "site-", true) == @all -- ["site-a", "site-b"]
      assert matching(tenant, "url", "not_contains", "site-", true) == ["site-a", "site-b"]
    end
  end
end
