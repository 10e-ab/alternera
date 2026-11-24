defmodule AlterneraProxy.Resource.Transformers.AddJsonApi do
  @moduledoc """
  Writes the resource's `json_api` section from `expose api:`: the type
  `"<package id>.<resource id>"`, the base
  `/tenants/:tenant_id/resources/<package id>/<resource id>` and one route per
  exposed kind on the primary action of its type. With nothing exposed the
  section stays empty and the proxy serves no route for the resource.

  AshJsonApi turns each path parameter into an argument of the route's read
  action or, failing that, a filter on a public attribute. `tenant_id` is
  private (the tenant comes from the path through the proxy's router), so
  the routes read through `#{inspect(:alternera_json_api_read)}`, a read action
  this transformer adds with a `tenant_id` argument that nothing uses: the
  index and get routes run it, and the patch and delete routes fetch their
  record with it. It reads like a plain read; a filter or preparation on the
  resource's own primary read does not apply to the API.
  """

  use Spark.Dsl.Transformer

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Verifiers
  alias AlterneraProxy.Resource.Verifiers.Expose
  alias Spark.Dsl.Transformer

  @impl true
  def after?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def after?(_), do: false

  @impl true
  def before?(AshJsonApi.Resource.Transformers.PrependRoutePrefix), do: true
  def before?(AshJsonApi.Resource.Transformers.ValidateNoOverlappingRoutes), do: true
  def before?(_), do: false

  @read_action :alternera_json_api_read

  @doc "The read action the JSON:API routes run."
  @spec read_action() :: atom()
  def read_action, do: @read_action

  @impl true
  def transform(dsl) do
    routes = Info.expose_api(dsl)

    case {routes, Verifiers.identity(dsl)} do
      {[], _} ->
        {:ok, dsl}

      # The Verify persister reports a resource without an identity.
      {_, nil} ->
        {:ok, dsl}

      {routes, %{package_id: package, resource_id: id}} ->
        dsl =
          dsl
          |> Transformer.set_option([:json_api], :type, "#{package}.#{id}")
          |> Transformer.set_option(
            [:json_api, :routes],
            :base,
            "/tenants/:tenant_id/resources/#{package}/#{id}"
          )

        dsl = add_read_action(dsl)
        {:ok, Enum.reduce(routes, dsl, &add_route/2)}
    end
  end

  defp add_read_action(dsl) do
    argument =
      Transformer.build_entity!(Ash.Resource.Dsl, [:actions, :read], :argument,
        name: :tenant_id,
        type: :uuid,
        allow_nil?: true,
        public?: true,
        description: "The tenant in the path; the router sets the tenant from it."
      )

    # `page[limit]` and `page[offset]` on the index route.
    pagination =
      Transformer.build_entity!(Ash.Resource.Dsl, [:actions, :read], :pagination,
        offset?: true,
        countable: true,
        required?: false,
        default_limit: 50,
        max_page_size: 200
      )

    action =
      Transformer.build_entity!(Ash.Resource.Dsl, [:actions], :read,
        name: @read_action,
        description: "Reads records for the JSON:API routes.",
        arguments: [argument],
        pagination: [pagination]
      )

    Transformer.add_entity(dsl, [:actions], action, type: :append)
  end

  defp add_route(route, dsl) do
    case Expose.primary_action(dsl, Expose.route_type(route)) do
      # The Verify persister names the missing action.
      nil ->
        dsl

      action ->
        {:ok, entity} =
          Transformer.build_entity(
            AshJsonApi.Resource,
            [:json_api, :routes],
            route,
            route_opts(route, action)
          )

        Transformer.add_entity(dsl, [:json_api, :routes], entity, type: :append)
    end
  end

  defp route_opts(route, _action) when route in [:index, :get], do: [action: @read_action]

  defp route_opts(route, action) when route in [:patch, :delete],
    do: [action: action.name, read_action: @read_action]

  defp route_opts(_route, action), do: [action: action.name]
end
