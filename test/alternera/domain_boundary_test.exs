defmodule Alternera.DomainBoundaryTest do
  use ExUnit.Case, async: true

  alias Ash.Domain.Info

  @domains [
    Alternera.Assistant,
    Alternera.Editing,
    Alternera.Mcp,
    Alternera.Observatory,
    Alternera.Pipelines,
    Alternera.Proxy,
    Alternera.SSL,
    Alternera.Search,
    Alternera.Specs,
    Alternera.Telemetry,
    Alternera.Testing
  ]

  test "a domain keeps its boundary's options and its own" do
    for domain <- @domains do
      [definition] = Keyword.fetch!(domain.__info__(:attributes), Boundary)

      assert definition.opts[:top_level?], inspect(domain)
      assert definition.opts[:exports] == :all, inspect(domain)
      assert Alternera in definition.opts[:deps], inspect(domain)

      assert Info.resources(domain) != [], inspect(domain)
    end
  end
end
