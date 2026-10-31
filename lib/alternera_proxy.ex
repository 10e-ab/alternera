defmodule AlterneraProxy do
  @moduledoc """
  AlterneraProxy keeps the contexts that define your domain
  and business logic.

  Contexts are also responsible for managing your data, regardless
  if it comes from the database, an external API or others.

  ## Boundary

  This module is the root of the Kernel boundary (the `boundary` library's
  compiler, first in `mix.exs`'s `:compilers`): every `AlterneraProxy.*`
  module that no other boundary claims. It depends on no other boundary, so
  a reference from here into `AlterneraProxyWeb.*`, `Proxy`, `Pipelines` or
  `Testing` is a compiler warning, and CI compiles with
  `--warnings-as-errors`.

  A boundary is one namespace, so `Proxy`, `SSL`, `Pipelines`, `Testing` and
  the rest each declare a boundary of their own with `top_level?: true`.
  Nesting them here would not fence anything: a parent's `exports: :all`
  re-exports its children, so anything that depends on the Kernel could call
  them all. The rule the layering exists for is that `Proxy` has neither
  `Pipelines` nor `Testing` in its deps, and reaches them only through
  `Proxy.Interceptors`. `AlterneraProxy.Application` is a boundary of its own
  above all of them, because it starts them all. Where the core needs a web
  piece it asks a module of its own that config names the web implementation
  of (`EndpointConfig`, `UserGuide`).

  `dirty_xrefs` is the list of references that point the wrong way, here and
  on the other boundaries. Each is a call this layering would rather not have
  and that cannot become a dep without closing a cycle. The compiler reports
  an entry nothing uses any more, so the list only shrinks. See "Boundaries"
  in `docs/internals/chapters/appendix.adoc`.
  """

  use Boundary,
    deps: [],
    dirty_xrefs: [
      # Tenant lifecycle: deleting or disabling a tenant clears its caches.
      AlterneraProxy.Pipelines.Cache,
      AlterneraProxy.Pipelines.Evaluator,
      AlterneraProxy.Pipelines.Runtime,
      AlterneraProxy.Pipelines.Store,
      AlterneraProxy.Proxy.Authenticator,
      AlterneraProxy.Proxy.ConnectionTracker,
      AlterneraProxy.ReverseProxy.SiteCache,
      AlterneraProxy.SSL.CertificateManager,
      AlterneraProxy.SSL.ClientIdentityStore,
      AlterneraProxy.SSL.ProxyClientCertStore,
      AlterneraProxy.SSL.TenantCaProvisioner,
      AlterneraProxy.Testing.TestsRuntime,
      AlterneraProxy.Testing.TestsStorage,
      AlterneraProxy.Assistant.Access,
      AlterneraProxy.Search.MaskedSearch,
      # Matching and host patterns use helpers that live a layer up.
      AlterneraProxy.Pipelines.Matcher,
      AlterneraProxy.Proxy.HttpUtils,
      AlterneraProxy.Testing.VariableSubstitutor,
      # A settings change reaches the running proxy.
      AlterneraProxy.Proxy.PoolManager,
      AlterneraProxy.Proxy.SsrfAllowlist,
      AlterneraProxy.SSL.TenantCertificate,
      # Shared helpers and health probes.
      AlterneraProxy.ExportImport.OrderedMap,
      AlterneraProxy.Proxy.AcceptWorkerSupervisor,
      AlterneraProxy.Proxy.BodySpool,
      AlterneraProxy.Proxy.HeaderUtils,
      AlterneraProxy.Proxy.HttpProxyServer,
      AlterneraProxy.Proxy.ProxyHelpers
    ],
    exports: :all
end
