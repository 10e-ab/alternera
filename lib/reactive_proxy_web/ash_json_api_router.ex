defmodule ReactiveProxyWeb.AshJsonApiRouter do
  use AshJsonApi.Router,
    domains: [ReactiveProxy.RoutingRules],
    open_api: "/open_api"
end
