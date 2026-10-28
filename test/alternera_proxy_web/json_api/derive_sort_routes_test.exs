defmodule AlterneraProxyWeb.JsonApi.DeriveSortRoutesTest do
  @moduledoc """
  ash_json_api 1.7.1 reads the resource-level `derive_sort?` option under the
  key `:derive_sort` (`AshJsonApi.Resource.Info.derive_sort?/1`), so a
  resource that sets `derive_sort? false` still takes a client `sort` on any
  public attribute. The resources that set it do so because their stored
  values are masked only after the read, where a sort order tells a masked
  reader what the values are. The route-level option is read correctly, so
  each of their index routes has to carry it as well; this holds them to it.
  """

  use ExUnit.Case, async: true

  alias AshJsonApi.Resource.Info
  alias Spark.Dsl.Extension

  @domains [
    AlterneraProxy.Pipelines,
    AlterneraProxy.Proxy,
    AlterneraProxy.Testing,
    AlterneraProxy.Accounts,
    AlterneraProxy.SSL,
    AlterneraProxy.Observatory
  ]

  test "a resource that turns client sorting off turns it off on its index routes" do
    offenders =
      for domain <- @domains,
          resource <- Ash.Domain.Info.resources(domain),
          AshJsonApi.Resource in Spark.extensions(resource),
          Extension.get_opt(resource, [:json_api], :derive_sort?, true) == false,
          route <- Info.routes(resource),
          route.type == :index,
          route.derive_sort? do
        {resource, route.action}
      end

    assert offenders == []
  end
end
