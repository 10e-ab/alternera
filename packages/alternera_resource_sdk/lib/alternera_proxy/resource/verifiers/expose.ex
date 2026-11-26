defmodule AlterneraProxy.Resource.Verifiers.Expose do
  @moduledoc """
  Rule 5: every route in `expose api:` has a primary action of its type
  (`:index` and `:get` a read, `:post` a create, `:patch` an update,
  `:delete` a destroy), every other name in it and every name in
  `read_only_actions` is a generic action of the resource (`action :name,
  type`), and every action in `expose mcp:` exists.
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
      Enum.reject(Info.expose_routes(dsl), &primary_action(dsl, route_type(&1)))

    missing_actions =
      Enum.reject(Info.expose_mcp(dsl), &Ash.Resource.Info.action(dsl, &1))

    not_generic =
      for {option, names} <- [
            {"expose api:", Info.expose_api_actions(dsl)},
            {"read_only_actions", Info.read_only_actions(dsl)}
          ],
          name <- names,
          not generic?(dsl, name),
          do: "#{option} #{inspect(name)} is not a generic action of the resource"

    case {missing_routes, missing_actions, not_generic} do
      {[], [], []} ->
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
               ) ++ not_generic,
             "; "
           )
         )}
    end
  end

  defp generic?(dsl, name), do: match?(%{type: :action}, Ash.Resource.Info.action(dsl, name))

  @doc "The primary action of `type`, or the only one of that type; `nil` when there is none."
  @spec primary_action(module() | map(), atom()) :: Ash.Resource.Actions.action() | nil
  def primary_action(dsl, type) do
    case Enum.filter(Ash.Resource.Info.actions(dsl), &(&1.type == type)) do
      [only] -> only
      actions -> Enum.find(actions, & &1.primary?)
    end
  end
end
