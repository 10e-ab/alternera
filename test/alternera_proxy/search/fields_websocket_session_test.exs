defmodule AlterneraProxy.Search.Fields.WebSocketSessionTest do
  @moduledoc """
  The WebSocket session advanced-search catalogue, run through the generic
  tree walker against real rows: the URL's path rule, the string, enum and
  counter fields, and the negated close code that must keep open sessions.
  """
  use AlterneraProxy.DataCase, async: true

  import Ash.Query

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.Search.Fields
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    {:ok, tenant} =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "WS Session Fields #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    open =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://chat.example.test/room?token=1",
        upstream_host: "chat.example.test",
        status: "connected",
        bytes_sent: 10,
        bytes_received: 20
      })

    normal =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://feed.example.test/stream",
        upstream_host: "feed.example.test",
        protocol: "ws",
        status: "closed",
        disconnected_at: DateTime.utc_now(),
        close_code: 1000,
        close_reason: "bye",
        bytes_sent: 5_000,
        bytes_received: 9_000
      })

    abnormal =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://feed.example.test/other",
        upstream_host: "feed.example.test",
        client_ip: "10.1.2.3",
        status: "closed",
        disconnected_at: DateTime.utc_now(),
        close_code: 1006,
        close_reason: "abnormal closure"
      })

    %{tenant: tenant, open: open, normal: normal, abnormal: abnormal}
  end

  describe "apply_condition/5 through QueryBuilder.build_query/3" do
    test "url contains reads the path, eq the whole stored URL", ctx do
      assert ids(ctx, [cond("url", "contains", "/room")]) == [ctx.open.id]
      assert ids(ctx, [cond("url", "contains", "token=1")]) == []

      assert ids(ctx, [cond("url", "eq", "wss://feed.example.test/stream")]) == [ctx.normal.id]
    end

    test "host, client ip and protocol", ctx do
      assert ids(ctx, [cond("upstream_host", "contains", "feed.")]) ==
               Enum.sort([ctx.normal.id, ctx.abnormal.id])

      assert ids(ctx, [cond("client_ip", "eq", "10.1.2.3")]) == [ctx.abnormal.id]
      assert ids(ctx, [cond("protocol", "eq", "ws")]) == [ctx.normal.id]
    end

    test "status takes the recorder's words", ctx do
      assert ids(ctx, [cond("status", "eq", "connected")]) == [ctx.open.id]

      assert ids(ctx, [cond("status", "in", ["closed"])]) ==
               Enum.sort([ctx.normal.id, ctx.abnormal.id])
    end

    test "a negated close code keeps the sessions that are still open", ctx do
      assert ids(ctx, [cond("close_code", "eq", "1006")]) == [ctx.abnormal.id]

      assert ids(ctx, [cond("close_code", "not_eq", "1006")]) ==
               Enum.sort([ctx.open.id, ctx.normal.id])

      assert ids(ctx, [cond("close_code", "not_in", "1000,1006")]) == [ctx.open.id]
      assert ids(ctx, [cond("close_code", "gt", "1000")]) == [ctx.abnormal.id]
    end

    test "a negated close reason keeps the sessions without one", ctx do
      assert ids(ctx, [cond("close_reason", "contains", "abnormal")]) == [ctx.abnormal.id]

      assert ids(ctx, [cond("close_reason", "not_contains", "abnormal")]) ==
               Enum.sort([ctx.open.id, ctx.normal.id])
    end

    test "the counters compare whole numbers", ctx do
      assert ids(ctx, [cond("bytes_received", "gte", "9000")]) == [ctx.normal.id]

      assert ids(ctx, [cond("bytes_sent", "lt", "100"), cond("status", "eq", "connected")]) ==
               [ctx.open.id]
    end

    test "the session id takes equality and a trailing fragment", ctx do
      assert ids(ctx, [cond("id", "eq", ctx.normal.id)]) == [ctx.normal.id]

      # The trailing characters: the leading ones are a millisecond timestamp
      # that every fixture written in the same instant shares.
      fragment = String.slice(ctx.abnormal.id, -12, 12)
      assert ids(ctx, [cond("id", "contains", fragment)]) == [ctx.abnormal.id]
    end
  end

  describe "a bar in a contains value" do
    test "matches a session whose path holds either term", ctx do
      assert ids(ctx, [cond("url", "contains", "/room|/other")]) ==
               Enum.sort([ctx.open.id, ctx.abnormal.id])

      assert ids(ctx, [cond("close_reason", "contains", "bye|abnormal")]) ==
               Enum.sort([ctx.normal.id, ctx.abnormal.id])
    end
  end

  describe "the catalogue" do
    test "validate_query/2 refuses an HTTP field and accepts every session field" do
      assert {:error, _} =
               QueryBuilder.validate_query(
                 tree([cond("method", "eq", "GET")]),
                 Fields.WebSocketSession
               )

      for {field, config} <- Fields.WebSocketSession.supported_fields() do
        assert {:ok, :valid} =
                 QueryBuilder.validate_query(
                   tree([cond(field, Atom.to_string(hd(config.operators)), "x")]),
                   Fields.WebSocketSession
                 )
      end
    end

    test "a new condition starts on url, and the recorder's handle is not offered" do
      assert Fields.WebSocketSession.default_field() == "url"
      refute Fields.WebSocketSession.valid_field?("session_id")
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

  defp ids(ctx, conditions), do: run(ctx, tree(conditions))

  # Every traffic read must carry an id bound; an hour back covers the rows
  # the fixtures just wrote.
  defp run(ctx, structure) do
    {:ok, query} =
      QueryBuilder.build_query(
        # The catalogue's own conditions, matched against the stored values:
        # the masked forms are MaskedSearch's to test.
        QueryBuilder.search_stored_values(WebSocketSession),
        structure,
        Fields.WebSocketSession
      )

    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    query
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end
end
