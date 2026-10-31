defmodule AlterneraProxy.Proxy.Interceptors do
  @moduledoc """
  The seam between the proxy and what intercepts its traffic.

  The proxy forwards and records. Everything else it does to an exchange,
  running pipelines, answering mocks, watching with spies, comes from two
  implementations it does not name: `Proxy.Interceptors.PipelineHook` and
  `Proxy.Interceptors.TestHook` are behaviours the proxy owns, and the codecs
  call them as plain modules. `config.exs` names the implementations
  (`:proxy_interceptors`, today `Pipelines.ProxyHook` and `Testing.ProxyHook`)
  and `load!/0` puts them where the hooks read them, at application start.

  The implementations sit in `:persistent_term`, so a call through a hook
  costs one term lookup and one dynamic call in the caller's own process: no
  message, no `Application.get_env/2`. Nothing replaces them at runtime; a
  second `put` of a different module would trigger a global GC.
  """

  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.Proxy.Interceptors.TestHook

  @doc """
  Loads the configured implementations. Raises when one is missing, so a
  boot without them stops here rather than at the first request.
  """
  @spec load!() :: :ok
  def load! do
    configured = Application.fetch_env!(:alternera_proxy, :proxy_interceptors)

    PipelineHook.register(loaded!(Keyword.fetch!(configured, :pipelines)))
    TestHook.register(loaded!(Keyword.fetch!(configured, :tests)))
  end

  defp loaded!(module) do
    Code.ensure_loaded!(module)
    module
  end
end
