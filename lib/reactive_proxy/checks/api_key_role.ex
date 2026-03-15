defmodule ReactiveProxy.Checks.ApiKeyRole do
  @moduledoc """
  Ash policy check that verifies the authenticated API key has one of the required roles.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(opts) do
    roles = List.wrap(opts[:roles])
    "API key role is one of: #{Enum.join(roles, ", ")}"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, _context, opts) do
    api_key = get_in(actor, [Access.key(:__metadata__, %{}), :api_key])

    case api_key do
      %{role: :super_admin} -> true
      %{role: role} -> role in List.wrap(opts[:roles])
      _ -> false
    end
  end
end
