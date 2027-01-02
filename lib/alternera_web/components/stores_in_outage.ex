defmodule AlterneraWeb.Components.StoresInOutage do
  @moduledoc """
  The persistent stores that stop or can only be read without the database
  (`Alternera.Pipelines.Store.Outage`), as a table: in the question before an
  administrator declares the database offline, and on the page of an outage.
  """
  use AlterneraWeb, :html

  alias Alternera.Pipelines.Store.Outage
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.Components.TrustedRoots

  @named 5

  @doc "What the table shows of `tenants` (ids, or `:all`), with each tenant's name, by that name."
  @spec rows(:all | [String.t()]) :: [map()]
  def rows(tenants \\ :all) do
    affected = Outage.affected(tenants)

    names =
      for id <- affected |> Enum.map(& &1.tenant_id) |> Enum.uniq(),
          into: %{},
          do: {id, tenant_name(SignInCopy.tenant(id), id)}

    affected
    |> Enum.map(&Map.put(&1, :tenant, names[&1.tenant_id]))
    |> Enum.sort_by(&{String.downcase(&1.tenant), &1.tenant_id, &1.effect != :stops, &1.store})
  end

  defp tenant_name(%{name: name}, _id), do: name
  defp tenant_name(_unknown, id), do: id

  attr :id, :string, required: true
  attr :stores, :list, required: true, doc: "what `rows/1` answers"
  attr :timezone, :string, default: "Etc/UTC"

  attr :now?, :boolean,
    default: false,
    doc: "the database is away: a store that is read says how old its copy is"

  def stores_in_outage(assigns) do
    ~H"""
    <div id={@id}>
      <div class="overflow-x-auto max-h-96 overflow-y-auto">
        <table class="alternera-table alternera-table-compact text-sm">
          <thead>
            <tr>
              <th>Store</th>
              <th>Tenant</th>
              <th>What happens</th>
              <th>Pipelines that use it</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={store <- @stores}
              class="align-top"
              data-store={store.store}
              data-effect={store.effect}
            >
              <td class="font-mono">{store.store}</td>
              <td>{store.tenant}</td>
              <td>
                <.alternera_badge color={colour(store.effect)} variant="pill">
                  {word(store.effect)}
                </.alternera_badge>
                <div :if={store.why} class="mt-1 text-xs text-gray-600 dark:text-gray-300">
                  {store.why}
                </div>
                <div
                  :if={@now? and store.copied_at}
                  class="mt-1 text-xs text-gray-600 dark:text-gray-300"
                >
                  As it was at {TrustedRoots.format_time(store.copied_at, @timezone)}
                </div>
              </td>
              <td>{pipelines(store.pipelines)}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p class="mt-2 text-xs text-gray-600 dark:text-gray-300">
        Pipelines are found by the store's name in their steps. One that works the name out while it runs is not listed.
      </p>
    </div>
    """
  end

  defp colour(:stops), do: "fuchsia"
  defp colour(:read_only), do: "orange"

  defp word(:stops), do: "Stops"
  defp word(:read_only), do: "Read only"

  defp pipelines([]), do: "None found"

  defp pipelines(names) do
    {named, more} = Enum.split(names, @named)
    Enum.join(named, ", ") <> if(more == [], do: "", else: " and #{length(more)} more")
  end
end
