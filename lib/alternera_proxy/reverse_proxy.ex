defmodule AlterneraProxy.ReverseProxy do
  @moduledoc """
  The reverse-proxy door: sites, listeners and ingress. It holds no code of
  its own; the module is the root of the boundary below.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.{Proxy, SSL}, AlterneraProxy.Proxy.Streaming.H1Grammar],
    exports: :all
end
