defmodule AlterneraProxy.Testing.SpyExecutionBroadcastTest do
  @moduledoc """
  A test execution must reach TWO places: the PubSub topic that drives the
  badge on the tests list, and the `test_executions` StreamBuffer stream the
  live Executions tab renders from.

  The spy path in `HttpExchangeRecorder` sent only the first, so spy
  executions did not appear in the Executions tab until a manual refresh —
  while mock executions (recorded through `TestExecutor`) did.
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.StreamTypes
  alias AlterneraProxy.Testing.TestExecutor

  setup do
    tenant_id = Ecto.UUID.generate()
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "tenant:#{tenant_id}:tests")

    # Subscribe to the batched stream the Executions tab consumes
    stream_type = StreamTypes.test_executions(StreamTypes.normalize_tenant_id(tenant_id))
    AlterneraProxy.StreamBuffer.subscribe([stream_type], self())

    on_exit(fn -> AlterneraProxy.StreamBuffer.unsubscribe(self()) end)

    {:ok, tenant_id: tenant_id, stream_type: stream_type}
  end

  test "broadcasting an execution reaches both the badge and the live tab", %{
    tenant_id: tenant_id
  } do
    execution = %{
      id: Ecto.UUID.generate(),
      test_id: Ecto.UUID.generate(),
      tenant_id: tenant_id,
      execution_type: :spy,
      execution_result: :success
    }

    TestExecutor.broadcast_execution_result(execution, tenant_id)

    # 1. The lightweight badge message for the tests list
    assert_receive {:test_execution, _test_id, :success}, 1_000

    # 2. The batched stream message the Executions tab renders. Without this
    #    the row only appears on a manual refresh.
    assert_receive {:stream_batch, _stream_type, %{messages: messages}}, 2_000
    assert Enum.any?(messages, &match?({:test_execution, %{execution_type: :spy}}, &1))
  end
end
