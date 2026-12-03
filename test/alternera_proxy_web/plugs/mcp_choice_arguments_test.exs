defmodule AlterneraProxyWeb.Plugs.McpChoiceArgumentsTest do
  @moduledoc """
  A choice argument (`:atom` with `one_of`, or an array of them) given a
  word it does not take is refused at `/mcp` with the values it takes
  (`Mcp.ChoiceArguments`), whether or not the word is an atom somewhere:
  Ash alone says a bare "is invalid" for one that is not.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.McpRpc

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Mcp.ChoiceArguments

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant)
    key = create_api_key(user, tenant)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    %{conn: conn}
  end

  defp call(conn, name, input),
    do: rpc(conn, "tools/call", %{name: name, arguments: %{input: input}})

  test "a word that is no atom is refused with the values the argument takes", %{conn: conn} do
    word = "record_#{System.unique_integer([:positive])}_nowhere"

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             call(conn, "update_tenant_recording", %{recording_mode: word})

    assert text == ~s(recording_mode: "#{word}" is not one of record_all, record_selected)
  end

  test "an array of choices names each word it does not take", %{conn: conn} do
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             call(conn, "update_tenant_protocol", %{
               allowed_inbound_protocols: ["http1", "h9"],
               protocol_bridging: "sometimes"
             })

    assert text =~
             ~s(allowed_inbound_protocols: "h9" is not one of http1, https1, h2c, h2, ws, wss)

    assert text =~ ~s(protocol_bridging: "sometimes" is not one of any, same_only)
  end

  test "allowed words, an empty word and other arguments pass" do
    assert ChoiceArguments.refusal("update_tenant_recording", %{
             "recording_mode" => "record_selected",
             "database_outage_policy" => "",
             "recorded_hosts" => ["example.com"]
           }) == nil

    assert ChoiceArguments.refusal("update_tenant_protocol", %{
             "allowed_outbound_protocols" => ["http1", "h2"]
           }) == nil

    # Not a tool, or not a map of arguments: nothing to say.
    assert ChoiceArguments.refusal("no_such_tool", %{"recording_mode" => "x"}) == nil
    assert ChoiceArguments.refusal("update_tenant_recording", "x") == nil
  end

  test "the protocol arguments take the tenant's own lists" do
    tool =
      AlterneraProxy.Mcp
      |> AshAi.Info.tools()
      |> Enum.find(&(&1.name == :update_tenant_protocol))

    one_of = fn name ->
      tool.resource
      |> Ash.Resource.Info.action(tool.action)
      |> Map.fetch!(:arguments)
      |> Enum.find(&(&1.name == name))
      |> Map.fetch!(:constraints)
      |> get_in([:items, :one_of])
    end

    assert one_of.(:allowed_inbound_protocols) == Tenant.valid_inbound_protocols()
    assert one_of.(:allowed_outbound_protocols) == Tenant.valid_outbound_protocols()
    assert one_of.(:allowed_protocol_bridges) == Tenant.valid_protocol_bridges()
  end
end
