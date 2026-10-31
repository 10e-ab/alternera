defmodule AlterneraProxy.DomainBoundaryTest do
  use ExUnit.Case, async: true

  alias Ash.Domain.Info

  @domains [
    AlterneraProxy.Assistant,
    AlterneraProxy.Editing,
    AlterneraProxy.Mcp,
    AlterneraProxy.Observatory,
    AlterneraProxy.Pipelines,
    AlterneraProxy.Proxy,
    AlterneraProxy.SSL,
    AlterneraProxy.Search,
    AlterneraProxy.Telemetry,
    AlterneraProxy.Testing
  ]

  test "a domain keeps its boundary's options and its own" do
    for domain <- @domains do
      [definition] = Keyword.fetch!(domain.__info__(:attributes), Boundary)

      assert definition.opts[:top_level?], inspect(domain)
      assert definition.opts[:exports] == :all, inspect(domain)
      assert AlterneraProxy in definition.opts[:deps], inspect(domain)

      assert Info.resources(domain) != [], inspect(domain)
    end
  end
end
