defmodule AlterneraProxy.Resource.Verifiers.Expose do
  @moduledoc """
  Rule 5: every route in `expose api:` has a primary action of its type
  (`:index` and `:get` a read, `:post` a create, `:patch` an update,
  `:delete` a destroy), and every action in `expose mcp:` exists.
  """

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Verifiers

  @route_types %{index: :read, get: :read, post: :create, patch: :update, delete: :destroy}

  @doc "The action type a JSON:API route kind runs."
  @spec route_type(atom()) :: atom()
  def route_type(route), do: Map.fetch!(@route_types, route)

  @doc false
  def check(dsl, _identity) do
    missing_routes =
      Enum.reject(Info.expose_api(dsl), &primary_action(dsl, route_type(&1)))

    missing_actions =
      Enum.reject(Info.expose_mcp(dsl), &Ash.Resource.Info.action(dsl, &1))

    case {missing_routes, missing_actions} do
      {[], []} ->
        :ok

      _ ->
        {:error,
         Verifiers.message(
           "5 (exposure)",
           Enum.join(
             for(
               r <- missing_routes,
               do: "expose api: #{inspect(r)} needs a primary #{route_type(r)} action"
             ) ++
               for(
                 a <- missing_actions,
                 do: "expose mcp: #{inspect(a)} is not an action of the resource"
               ),
             "; "
           )
         )}
    end
  end

  @doc "The primary action of `type`, or the only one of that type; `nil` when there is none."
  @spec primary_action(module() | map(), atom()) :: Ash.Resource.Actions.action() | nil
  def primary_action(dsl, type) do
    case Enum.filter(Ash.Resource.Info.actions(dsl), &(&1.type == type)) do
      [only] -> only
      actions -> Enum.find(actions, & &1.primary?)
    end
  end
end
