defmodule AlterneraProxy.Search.Fields.ConnectionTest do
  @moduledoc """
  The inbound and outbound connection catalogues, run through the generic
  tree walker against real rows: the atom vocabularies, the status derived
  from `disconnected_at`, the handler id, and the negated conditions that
  must keep the connections still open.
  """
  use AlterneraProxy.DataCase, async: true

  import Ash.Query

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.{InboundConnection, OutboundConnection}
  alias AlterneraProxy.Search.Fields
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    {:ok, tenant} =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Conn Fields #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    open_in =
      ListFixtures.create_inbound_connection(tenant, %{
        connection_type: "http2",
        target_host: "api.example.test"
      })

    closed_in =
      ListFixtures.create_inbound_connection(tenant, %{
        connection_type: "passthrough",
        target_host: "tunnel.example.test",
        target_port: 8443,
        disconnected_at: DateTime.utc_now(),
        close_reason: "idle_timeout",
        bytes_sent: 5_000
      })

    open_out =
      ListFixtures.create_outbound_connection(tenant, %{
        pool_type: :streaming_h2_holder,
        host: "upstream-a.example.test"
      })

    closed_out =
      ListFixtures.create_outbound_connection(tenant, %{
        host: "upstream-b.example.test",
        connection_type: :http,
        port: 80,
        disconnected_at: DateTime.utc_now(),
        close_reason: "closed"
      })

    %{
      tenant: tenant,
      open_in: open_in,
      closed_in: closed_in,
      open_out: open_out,
      closed_out: closed_out
    }
  end

  describe "the inbound catalogue" do
    test "host, type and port", ctx do
      assert in_ids(ctx, [cond("host", "contains", "tunnel")]) == [ctx.closed_in.id]
      assert in_ids(ctx, [cond("type", "eq", "http2")]) == [ctx.open_in.id]

      assert in_ids(ctx, [cond("type", "in", "http2,passthrough")]) ==
               Enum.sort([ctx.open_in.id, ctx.closed_in.id])

      assert in_ids(ctx, [cond("target_port", "eq", "8443")]) == [ctx.closed_in.id]
    end

    test "status is derived from disconnected_at", ctx do
      assert in_ids(ctx, [cond("status", "eq", "open")]) == [ctx.open_in.id]
      assert in_ids(ctx, [cond("status", "not_eq", "open")]) == [ctx.closed_in.id]
      assert in_ids(ctx, [cond("status", "eq", "closed")]) == [ctx.closed_in.id]
    end

    test "a negated close reason keeps the connection still open", ctx do
      assert in_ids(ctx, [cond("close_reason", "contains", "idle")]) == [ctx.closed_in.id]
      assert in_ids(ctx, [cond("close_reason", "not_contains", "idle")]) == [ctx.open_in.id]
    end

    test "the handler id and the row uuid are two fields", ctx do
      assert in_ids(ctx, [cond("connection_number", "eq", ctx.closed_in.connection_id)]) ==
               [ctx.closed_in.id]

      assert in_ids(ctx, [cond("id", "eq", ctx.open_in.id)]) == [ctx.open_in.id]
    end

    test "the counters compare whole numbers", ctx do
      assert in_ids(ctx, [cond("bytes_sent", "gt", "100")]) == [ctx.closed_in.id]
    end
  end

  describe "the outbound catalogue" do
    test "pool, type, host and port", ctx do
      assert out_ids(ctx, [cond("pool", "eq", "streaming_h2_holder")]) == [ctx.open_out.id]
      assert out_ids(ctx, [cond("type", "eq", "http")]) == [ctx.closed_out.id]
      assert out_ids(ctx, [cond("host", "contains", "upstream-a")]) == [ctx.open_out.id]
      assert out_ids(ctx, [cond("port", "lt", "443")]) == [ctx.closed_out.id]
    end

    test "status and a negated close reason", ctx do
      assert out_ids(ctx, [cond("status", "eq", "closed")]) == [ctx.closed_out.id]
      assert out_ids(ctx, [cond("close_reason", "not_eq", "closed")]) == [ctx.open_out.id]
    end

    test "an unknown pool is ignored rather than interned", ctx do
      assert out_ids(ctx, [cond("pool", "eq", "no_such_pool")]) ==
               Enum.sort([ctx.open_out.id, ctx.closed_out.id])
    end
  end

  describe "a bar in a contains value" do
    test "matches an inbound host holding either term", ctx do
      assert in_ids(ctx, [cond("host", "contains", "api.|tunnel.")]) ==
               Enum.sort([ctx.open_in.id, ctx.closed_in.id])

      assert in_ids(ctx, [cond("host", "contains", "tunnel.|no-such-host")]) ==
               [ctx.closed_in.id]
    end

    test "matches an outbound host holding either term", ctx do
      assert out_ids(ctx, [cond("host", "contains", "upstream-a|upstream-b")]) ==
               Enum.sort([ctx.open_out.id, ctx.closed_out.id])

      assert out_ids(ctx, [cond("host", "contains", "upstream-b|no-such-host")]) ==
               [ctx.closed_out.id]
    end
  end

  describe "the catalogues" do
    test "validate_query/2 accepts every field and refuses an HTTP one" do
      for catalogue <- [Fields.InboundConnection, Fields.OutboundConnection] do
        assert {:error, _} =
                 QueryBuilder.validate_query(tree([cond("method", "eq", "GET")]), catalogue)

        for {field, config} <- catalogue.supported_fields() do
          assert {:ok, :valid} =
                   QueryBuilder.validate_query(
                     tree([cond(field, Atom.to_string(hd(config.operators)), "x")]),
                     catalogue
                   )
        end

        assert catalogue.default_field() == "host"
        assert :contains in catalogue.supported_fields()["host"].operators
      end
    end

    test "the enum values are the resources' own" do
      assert "passthrough" in Fields.InboundConnection.supported_fields()["type"].values
      assert "streaming_h1_pool" in Fields.OutboundConnection.supported_fields()["pool"].values
    end
  end

  defp cond(field, operator, value),
    do: %{"field" => field, "operator" => operator, "value" => value, "enabled" => true}

  defp tree(conditions) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => conditions,
      "groups" => []
    }
  end

  defp in_ids(ctx, conditions),
    do: run(ctx, InboundConnection, Fields.InboundConnection, tree(conditions))

  defp out_ids(ctx, conditions),
    do: run(ctx, OutboundConnection, Fields.OutboundConnection, tree(conditions))

  # Every traffic read must carry an id bound; an hour back covers the rows
  # the fixtures just wrote.
  defp run(ctx, resource, catalogue, structure) do
    {:ok, query} = QueryBuilder.build_query(resource, structure, catalogue)
    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    query
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end
end
