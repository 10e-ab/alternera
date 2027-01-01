defmodule Alternera.Accounts.Changes.TellOfUser do
  @moduledoc """
  Tells what signs users in while the database is away
  (`Accounts.Hooks.user_access_changed/1`) that a user was made or removed, or
  that what decides their sign-in was changed: a password changed a minute
  before an outage is the one that counts in it.

  Attached to the whole resource. What ordinary use writes (the time of the
  last sign-in, a preference) is not told of.
  """
  use Ash.Resource.Change

  alias Alternera.Accounts.Hooks

  @decides [
    :email,
    :hashed_password,
    :disabled,
    :is_super_admin,
    :must_change_password,
    :setup_pending,
    :made_for_guest
  ]

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, user} = result ->
        if decides?(changeset), do: Hooks.user_access_changed(id(changeset, user))
        result

      _changeset, result ->
        result
    end)
  end

  defp decides?(%{action_type: :update} = changeset),
    do: Enum.any?(@decides, &Ash.Changeset.changing_attribute?(changeset, &1))

  defp decides?(_made_or_removed), do: true

  defp id(%{data: %{id: id}}, _user) when is_binary(id), do: id
  defp id(_changeset, user), do: user.id
end
