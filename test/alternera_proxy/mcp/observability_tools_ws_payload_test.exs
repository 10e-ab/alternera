defmodule AlterneraProxy.Mcp.ObservabilityToolsWsPayloadTest do
  @moduledoc """
  The MCP `search_websocket_messages` `payload` filter searches both payload
  columns.

  A text message stores its full text in `payload_text`; a binary message
  stores only `payload_preview`. The Search page matches
  `payload_text OR payload_preview`; before this the tool matched
  `payload_text` alone, so a term in a binary message's preview never came
  back.

  Pins: a term found only in `payload_preview` (with `payload_text` nil)
  matches, a term found only in `payload_text` matches, and `|` alternatives
  reach both columns.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.ObservabilityTools
  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    session = ListFixtures.create_ws_session(tenant)

    # The fixture derives `payload_preview` and the size from `payload_text`,
    # so a binary message without inline text is built here directly.
    binary =
      WebSocketMessage
      |> Ash.Changeset.for_create(:create, %{
        session_id: session.id,
        direction: "server_to_client",
        message_type: "binary",
        opcode: 2,
        payload_size: 32,
        payload_text: nil,
        payload_preview: "binary frame with a needle inside",
        sequence_number: System.unique_integer([:positive, :monotonic]),
        timestamp: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    # A text long enough that the preview cuts off before the searched term.
    long_text = String.duplicate("a", 1_024) <> " haystack tail"
    text = ListFixtures.create_ws_message(tenant, session, %{payload_text: long_text})
    other = ListFixtures.create_ws_message(tenant, session, %{payload_text: "plain hello"})

    {:ok, tenant: tenant, binary: binary, text: text, other: other}
  end

  test "a term found only in payload_preview matches a message whose payload_text is nil", %{
    tenant: tenant,
    binary: binary
  } do
    assert binary.payload_text == nil

    assert {:ok, %{messages: [message], count: 1}} =
             run(:search_websocket_messages, %{hours: 1, payload: "needle"}, tenant)

    assert message.id == binary.id
  end

  test "a term found only in payload_text matches", %{tenant: tenant, text: text} do
    refute text.payload_preview =~ "haystack"

    assert {:ok, %{messages: [message], count: 1}} =
             run(:search_websocket_messages, %{hours: 1, payload: "HAYSTACK"}, tenant)

    assert message.id == text.id
  end

  test "| alternatives reach both columns", %{tenant: tenant, binary: binary, text: text} do
    assert {:ok, %{messages: messages, count: 2}} =
             run(:search_websocket_messages, %{hours: 1, payload: "needle|haystack"}, tenant)

    assert MapSet.new(messages, & &1.id) == MapSet.new([binary.id, text.id])
  end

  test "a LIKE metacharacter in the term is matched literally", %{tenant: tenant} do
    assert {:ok, %{messages: [], count: 0}} =
             run(:search_websocket_messages, %{hours: 1, payload: "need%e"}, tenant)
  end

  # MCP API-key authentication resolves the actor to the real User the key
  # belongs to, with the key in its Ash metadata; ObservabilityTools' policy
  # checks the actor's EFFECTIVE role (the lower of the key's role and the
  # user's current membership role — AlterneraProxy.Accounts.EffectiveRole).
  defp run(action, args, tenant) do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    ObservabilityTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end
end
