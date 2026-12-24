defmodule Alternera.Specs.Validations.RoleOfSystem do
  @moduledoc """
  Refuses a `role` on a link that is not to a system (only a system takes
  part as something), and a system's role that is not one of the six a
  request's systems have (`Alternera.Landscape.FlowRows.roles/0`): the
  spec's picture places a system by it.
  """

  use Ash.Resource.Validation

  alias Alternera.Landscape.FlowRows

  @impl true
  def validate(changeset, _opts, _context) do
    kind = Ash.Changeset.get_attribute(changeset, :kind)
    role = Ash.Changeset.get_attribute(changeset, :role)

    cond do
      is_nil(role) ->
        :ok

      kind != :system ->
        {:error, field: :role, message: "only a system has a role"}

      role in FlowRows.roles() ->
        :ok

      true ->
        {:error,
         field: :role, message: "#{role} is not one of #{Enum.join(FlowRows.roles(), ", ")}"}
    end
  end

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "the role is checked against the link's kind"}
end
