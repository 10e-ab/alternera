defmodule AlterneraProxy.RollingDeployCatchAllTest do
  @moduledoc """
  During a rolling deploy a node on newer code can broadcast a message this
  code has no clause for. A process that takes messages from other nodes
  logs and ignores one (`multi-instance.adoc`, Rolling deploys): without a
  catch-all it crashed, and `PoolManager` or `AuthTokenCache` crashing
  restarted the proxy listener after it in `Proxy.Supervisor`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @receivers [
    AlterneraProxy.Licensing.Loader,
    AlterneraProxy.Proxy.PoolManager,
    AlterneraProxy.SSL.TrustStore.Loader,
    AlterneraProxy.SsrfAllowlist.Loader,
    AlterneraProxy.StreamBuffer,
    AlterneraProxy.StreamBuffer.ClusterRelay,
    AlterneraProxy.Testing.AuthTokenCache,
    AlterneraProxy.Pipelines.Engine
  ]

  for module <- @receivers do
    # Without a catch-all the call raises FunctionClauseError.
    test "#{inspect(module)} ignores a message it does not know" do
      message = {:a_message_from_newer_code, "tenant", :"newer@127.0.0.1"}
      state = %{untouched: make_ref()}

      capture_log(fn ->
        assert {:noreply, ^state} = unquote(module).handle_info(message, state)
      end)
    end
  end
end
