defmodule AlterneraProxy.JsonApiPaginationTest do
  @moduledoc """
  Every JSON:API route that returns a collection must paginate, with a default
  page size of 100.

  This is an invariant test rather than a per-endpoint one because the failure
  it guards is silent. An `index` route whose action sets `required?: false`
  answers a request that names no page — or names one with a parameter
  AshJsonApi does not recognise, such as `page[size]` — by returning the whole
  result set; `default_limit` is never consulted. On `http_exchanges` that
  meant 34,936 records and 153 MB from a single unauthenticated-looking GET,
  47 seconds of it inside the serializer. Nothing about the response says it
  happened: the status is 200 and the payload is well-formed.

  `required?` defaults to true in Ash, so the invariant holds by omission; it
  is the explicit opt-out that has to be justified, and today nothing needs it.
  """

  use ExUnit.Case, async: true

  @default_page_size 100

  # Every domain that can carry a JSON:API resource. Read from config so a new
  # domain is covered the day it is added, not the day someone remembers this
  # file.
  defp domains, do: Application.fetch_env!(:alternera_proxy, :ash_domains)

  defp collection_routes do
    for domain <- domains(),
        resource <- Ash.Domain.Info.resources(domain),
        AshJsonApi.Resource in Spark.extensions(resource),
        route <- AshJsonApi.Resource.Info.routes(resource, domains()),
        route.type in [:index, :related],
        do: {resource, route}
  end

  test "there is at least one collection route to check" do
    # Guards against the introspection above silently returning [], which would
    # make every assertion below vacuous.
    assert length(collection_routes()) > 10
  end

  test "every collection route paginates" do
    unpaginated =
      for {resource, route} <- collection_routes(),
          action = Ash.Resource.Info.action(resource, route.action),
          action.type == :read,
          action.pagination == false,
          do: "#{inspect(resource)}.#{route.action} (#{route.type} #{route.route})"

    assert unpaginated == [],
           """
           These JSON:API collection routes return every matching row:

             #{Enum.join(unpaginated, "\n  ")}

           Add `pagination offset?: true, keyset?: true, default_limit: #{@default_page_size},
           max_page_size: 1000` to the backing read action. Point the route at a
           separate `:api_read` action when the one it names is also used
           internally — pagination changes the return value to a page struct.
           """
  end

  test "every collection route defaults to a page size of #{@default_page_size}" do
    wrong =
      for {resource, route} <- collection_routes(),
          action = Ash.Resource.Info.action(resource, route.action),
          action.type == :read,
          action.pagination != false,
          action.pagination.default_limit != @default_page_size,
          do:
            "#{inspect(resource)}.#{route.action} => #{inspect(action.pagination.default_limit)}"

    assert wrong == [],
           "Expected a default page size of #{@default_page_size}:\n  " <>
             Enum.join(wrong, "\n  ")
  end

  test "no collection route lets pagination be skipped" do
    optional =
      for {resource, route} <- collection_routes(),
          action = Ash.Resource.Info.action(resource, route.action),
          action.type == :read,
          action.pagination != false,
          not action.pagination.required?,
          not action.pagination.paginate_by_default?,
          do: "#{inspect(resource)}.#{route.action} (#{route.type} #{route.route})"

    assert optional == [],
           """
           These read actions back a JSON:API collection route but set
           `required?: false` without `paginate_by_default?: true`, so a request
           that names no recognised page parameter is answered UNPAGINATED and
           `default_limit` is ignored:

             #{Enum.join(optional, "\n  ")}
           """
  end
end
