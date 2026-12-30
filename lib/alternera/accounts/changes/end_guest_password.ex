defmodule Alternera.Accounts.Changes.EndGuestPassword do
  @moduledoc """
  Takes away the password of a user made for a guest login when they become
  more than a guest: with their first membership in a tenant, or as a super
  admin.

  An invitation made without mail is handed to the admin who made it, and
  whoever opens it chooses the password. For a guest that opens one person's
  view of that admin's own tenant. The same user made a member elsewhere, or
  a super admin, would let that admin in there too. Whether the link was
  handed over is not asked: the login that knew may be gone.

  Their sessions end with the password (`RevokeTokensOnPasswordChange`). The
  person sets a new one from a reset link, or a super admin sets it.

  Options:

    * `on: :membership`: the record is a `UserTenantMembership` just made.
    * `on: :super_admin`: the record is the `User`; acts when
      `is_super_admin` turns true.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{User, UserTenantMembership}
  alias Alternera.SystemActor

  @impl true
  def init(opts) do
    if opts[:on] in [:membership, :super_admin],
      do: {:ok, opts},
      else: {:error, "on must be :membership or :super_admin, got: #{inspect(opts[:on])}"}
  end

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, record ->
      with {:ok, %User{} = user} <- raised(opts[:on], changeset, record),
           {:ok, _user} <- end_password(user) do
        {:ok, Map.merge(record, cleared(opts[:on]))}
      else
        :no ->
          {:ok, record}

        {:error, error} ->
          Logger.error(
            "The password a guest login was made with could not be removed, so the user was " <>
              "not given more: #{inspect(error)}"
          )

          {:error, error}
      end
    end)
  end

  # The membership says nothing of the password; the user returned does.
  defp cleared(:membership), do: %{}
  defp cleared(:super_admin), do: %{hashed_password: nil}

  defp raised(
         :super_admin,
         %{data: %{is_super_admin: before}},
         %User{is_super_admin: true} = user
       )
       when before != true,
       do: first(user)

  defp raised(:super_admin, _changeset, _user), do: :no

  defp raised(:membership, _changeset, %{id: id, user_id: user_id}) do
    with {:ok, user} <- Ash.get(User, user_id, actor: SystemActor.new()), do: first(user, id)
  end

  # A user who was a member already has a password chosen since then. Guest
  # memberships are left out of the read (`Preparations.LeaveOutGuests`).
  defp first(user, membership_id \\ nil)

  defp first(%User{made_for_guest: true, hashed_password: hash} = user, membership_id)
       when is_binary(hash) do
    UserTenantMembership
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.Query.select([:id])
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, rows} -> if Enum.all?(rows, &(&1.id == membership_id)), do: {:ok, user}, else: :no
      {:error, error} -> {:error, error}
    end
  end

  defp first(_user, _membership_id), do: :no

  defp end_password(user) do
    Logger.warning(
      "User #{user.id} was made for a guest login and is more than a guest now: the password " <>
        "chosen from the invitation is removed and their sessions are ended"
    )

    user
    |> Ash.Changeset.for_update(:clear_guest_password, %{})
    |> Ash.update(actor: SystemActor.new())
  end
end
