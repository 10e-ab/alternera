defmodule AlterneraProxy.Mcp.TestingToolsResponseEncodingTest do
  @moduledoc """
  The MCP `create_test` / `update_test` tools carry a mock's serve-time
  `response_content_encoding`, and `get_test` reports it back.

  Same harness as `TestingToolsCompileTest`: the system actor (the tools
  read and write the Test resource, whose policies need a real actor), tenant
  passed as the action's tenant.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Test

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp actor, do: AlterneraProxy.SystemActor.new()

  defp stored_encoding(id, tenant) do
    Ash.get!(Test, id, tenant: tenant.id, authorize?: false).response_content_encoding
  end

  defp run(action, args, tenant) do
    TestingTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(), tenant: tenant.id)
    |> Ash.run_action()
  end

  test "create_test stores the coding and update_test changes and clears it", %{tenant: tenant} do
    assert {:ok, created} =
             run(
               :create_test,
               %{
                 name: "compressed mock",
                 type: "mock",
                 status_code: 200,
                 response_text_body: ~s({"ok":true}),
                 response_content_encoding: "gzip"
               },
               tenant
             )

    assert created.response_content_encoding == "gzip"
    assert stored_encoding(created.id, tenant) == "gzip"

    assert {:ok, updated} =
             run(:update_test, %{test_id: created.id, response_content_encoding: "br"}, tenant)

    assert updated.response_content_encoding == "br"

    rejected = %{test_id: created.id, response_content_encoding: "compress"}
    assert {:error, _} = run(:update_test, rejected, tenant)
    assert stored_encoding(created.id, tenant) == "br"
  end
end
