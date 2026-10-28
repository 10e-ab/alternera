defmodule AlterneraProxy.Search.QueryBuilderUuidFilterTest do
  @moduledoc """
  The simple form's id boxes take one full uuid. `validate_uuid_filter/1`
  shows "Must be a valid UUID" for anything else, and the filters that run
  the query apply the same rule: a refused value matches no rows. They used
  to search a fragment with ILIKE, so a box showing an error also listed
  every row whose id contained it.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  @inbound "0199a1a0-0000-7000-8000-0000000000aa"
  @other "0199a1a0-0000-7000-8000-0000000000cc"

  describe "validate_uuid_filter/1" do
    test "accepts blank and one full uuid in either case" do
      assert QueryBuilder.validate_uuid_filter(nil) == :ok
      assert QueryBuilder.validate_uuid_filter("") == :ok
      assert QueryBuilder.validate_uuid_filter(@inbound) == :ok
      assert QueryBuilder.validate_uuid_filter(String.upcase(@inbound)) == :ok
    end

    # Not trimmed: the monitor tabs share this validator and their own
    # filters cast the raw value, so a padded id they accepted would match
    # nothing (or, for the proxy-user filter, everything).
    test "refuses a fragment, a | list of full uuids and surrounding whitespace" do
      assert QueryBuilder.validate_uuid_filter("0199a1a0") == {:error, "Must be a valid UUID"}
      assert QueryBuilder.validate_uuid_filter("zzz") == {:error, "Must be a valid UUID"}

      assert QueryBuilder.validate_uuid_filter(" #{@inbound} ") ==
               {:error, "Must be a valid UUID"}

      assert QueryBuilder.validate_uuid_filter("#{@inbound}|#{@other}") ==
               {:error, "Must be a valid UUID"}
    end
  end

  describe "apply_id_filter/2 and apply_connection_id_filter/2" do
    setup do
      tenant = create_tenant()
      mine = create_exchange(tenant, "https://api.example.test/mine", @inbound)
      other = create_exchange(tenant, "https://api.example.test/other", @other)

      %{tenant: tenant, mine: mine, other: other}
    end

    test "a full id finds its row in either case", ctx do
      assert matched(ctx.tenant, &QueryBuilder.apply_id_filter(&1, ctx.mine.id)) == ["mine"]

      upper = String.upcase(ctx.mine.id)
      assert matched(ctx.tenant, &QueryBuilder.apply_id_filter(&1, upper)) == ["mine"]

      assert matched(ctx.tenant, &QueryBuilder.apply_connection_id_filter(&1, @inbound)) ==
               ["mine"]
    end

    test "blank is a no-op", ctx do
      assert matched(ctx.tenant, &QueryBuilder.apply_id_filter(&1, "")) == ["mine", "other"]

      assert matched(ctx.tenant, &QueryBuilder.apply_connection_id_filter(&1, "")) ==
               ["mine", "other"]
    end

    test "a value the validator refuses matches no rows", ctx do
      fragment = String.slice(ctx.mine.id, 0, 8)

      for value <- [fragment, "#{ctx.mine.id}|#{ctx.other.id}", " #{ctx.mine.id} ", "zzz"] do
        assert QueryBuilder.validate_uuid_filter(value) != :ok
        assert matched(ctx.tenant, &QueryBuilder.apply_id_filter(&1, value)) == []
      end

      for value <- [
            String.slice(@inbound, -8, 8),
            "#{@inbound}|#{@other}",
            " #{@inbound} ",
            "zzz"
          ] do
        assert QueryBuilder.validate_uuid_filter(value) != :ok
        assert matched(ctx.tenant, &QueryBuilder.apply_connection_id_filter(&1, value)) == []
      end
    end
  end

  defp create_exchange(tenant, url, inbound_connection_id) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      status_code: 200,
      requested_at: DateTime.utc_now(),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      inbound_connection_id: inbound_connection_id
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp matched(tenant, apply) do
    HttpExchange
    |> apply.()
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&Path.basename(&1.url))
    |> Enum.sort()
  end
end
