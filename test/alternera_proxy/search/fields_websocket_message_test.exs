defmodule AlterneraProxy.Search.Fields.WebSocketMessageTest do
  @moduledoc """
  The WebSocket advanced-search catalogue, run through the generic tree
  walker against real rows: every field and operator, the session join
  behind the URL field, and what the catalogue refuses.
  """
  use AlterneraProxy.DataCase, async: true

  import Ash.Query

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Search.Fields
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    {:ok, tenant} =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "WS Fields #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    chat =
      ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://a.example.test/chat?x=1"})

    feed = ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://b.example.test/feed"})

    alpha =
      ListFixtures.create_ws_message(tenant, chat, %{payload_text: "alpha one", payload_size: 9})

    beta =
      ListFixtures.create_ws_message(tenant, chat, %{
        payload_text: "beta two",
        direction: "server_to_client",
        message_type: "binary",
        payload_size: 2_048
      })

    gamma =
      ListFixtures.create_ws_message(tenant, feed, %{
        payload_text: "gamma three",
        payload_size: 11
      })

    %{tenant: tenant, chat: chat, feed: feed, alpha: alpha, beta: beta, gamma: gamma}
  end

  describe "apply_condition/5 through QueryBuilder.build_query/3" do
    test "payload contains matches the stored text; not_contains is its complement", ctx do
      assert ids(ctx, [cond("payload", "contains", "alpha")]) == [ctx.alpha.id]

      assert ids(ctx, [cond("payload", "not_contains", "alpha")]) ==
               Enum.sort([ctx.beta.id, ctx.gamma.id])
    end

    test "url contains matches the session's path, eq the whole stored URL", ctx do
      assert ids(ctx, [cond("url", "contains", "/chat")]) ==
               Enum.sort([ctx.alpha.id, ctx.beta.id])

      # The query string is not part of the path the contains condition reads.
      assert ids(ctx, [cond("url", "contains", "x=1")]) == []
      assert ids(ctx, [cond("url", "eq", "wss://b.example.test/feed")]) == [ctx.gamma.id]

      assert ids(ctx, [cond("url", "not_eq", "wss://b.example.test/feed")]) ==
               Enum.sort([ctx.alpha.id, ctx.beta.id])
    end

    test "direction and message_type take eq, not_eq, in and not_in", ctx do
      assert ids(ctx, [cond("direction", "eq", "server_to_client")]) == [ctx.beta.id]

      assert ids(ctx, [cond("direction", "not_eq", "server_to_client")]) ==
               Enum.sort([ctx.alpha.id, ctx.gamma.id])

      assert ids(ctx, [cond("message_type", "in", ["binary"])]) == [ctx.beta.id]

      assert ids(ctx, [cond("message_type", "not_in", ["binary"])]) ==
               Enum.sort([ctx.alpha.id, ctx.gamma.id])
    end

    test "payload_size compares whole bytes", ctx do
      assert ids(ctx, [cond("payload_size", "gt", "100")]) == [ctx.beta.id]
      assert ids(ctx, [cond("payload_size", "lte", "9")]) == [ctx.alpha.id]
      assert ids(ctx, [cond("payload_size", "eq", "11")]) == [ctx.gamma.id]
    end

    test "id and session_id take equality and a text fragment", ctx do
      assert ids(ctx, [cond("id", "eq", ctx.gamma.id)]) == [ctx.gamma.id]

      assert ids(ctx, [cond("session_id", "eq", ctx.chat.id)]) ==
               Enum.sort([ctx.alpha.id, ctx.beta.id])

      # The trailing characters: the leading ones are a millisecond timestamp
      # that every fixture written in the same instant shares.
      fragment = String.slice(ctx.feed.id, -12, 12)
      assert ids(ctx, [cond("session_id", "contains", fragment)]) == [ctx.gamma.id]
    end

    test "conditions combine with AND and a negated group inverts them", ctx do
      assert ids(ctx, [
               cond("url", "contains", "/chat"),
               cond("direction", "eq", "client_to_server")
             ]) ==
               [ctx.alpha.id]

      structure = %{
        "combinator" => "and",
        "not" => true,
        "enabled" => true,
        "conditions" => [cond("url", "contains", "/chat")],
        "groups" => []
      }

      assert run(ctx, structure) == [ctx.gamma.id]
    end
  end

  describe "a bar in a contains value" do
    test "matches a payload holding either term, and the negation neither", ctx do
      assert ids(ctx, [cond("payload", "contains", "alpha|gamma")]) ==
               Enum.sort([ctx.alpha.id, ctx.gamma.id])

      assert ids(ctx, [cond("payload", "not_contains", "alpha|gamma")]) == [ctx.beta.id]

      # The URL handler joins the session; each term still reads the path.
      assert ids(ctx, [cond("url", "contains", "/feed|/chat")]) ==
               Enum.sort([ctx.alpha.id, ctx.beta.id, ctx.gamma.id])
    end
  end

  describe "the catalogue" do
    test "validate_query/2 refuses an HTTP field and accepts every WebSocket field" do
      assert {:error, _} =
               QueryBuilder.validate_query(
                 tree([cond("method", "eq", "GET")]),
                 Fields.WebSocketMessage
               )

      for field <- Map.keys(Fields.WebSocketMessage.supported_fields()) do
        operator =
          field |> then(&Fields.WebSocketMessage.supported_fields()[&1].operators) |> hd()

        assert {:ok, :valid} =
                 QueryBuilder.validate_query(
                   tree([cond(field, Atom.to_string(operator), "x")]),
                   Fields.WebSocketMessage
                 )
      end
    end

    test "the HTTP catalogue keeps its own fields and the WebSocket one has none of them" do
      assert Map.has_key?(Fields.HttpExchange.supported_fields(), "method")
      refute Map.has_key?(Fields.WebSocketMessage.supported_fields(), "method")
      # Both offer `url`, which the default condition of a new tree names.
      assert Map.has_key?(Fields.WebSocketMessage.supported_fields(), "url")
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
    # The catalogue's own conditions, matched against the stored values: the
    # masked forms are MaskedSearch's to test.
    {:ok, query} =
      QueryBuilder.build_query(
        QueryBuilder.search_stored_values(WebSocketMessage),
        structure,
        Fields.WebSocketMessage
      )

    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    query
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end
end
