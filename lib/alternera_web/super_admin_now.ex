defmodule AlterneraWeb.SuperAdminNow do
  @moduledoc """
  Whether a user is a super admin at this moment, for an action that concerns
  the whole installation: the page they act on may have been open for hours.
  Read from the database, or from the copy in memory while that is away
  (`SignInCopy.read/2`). Refuses when neither knows.
  """

  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Licensing
  alias Alternera.Proxy.SignInCopy
  alias Alternera.SystemActor

  @doc "The user as they are now, or `:error`, which is logged."
  @spec fetch(map()) :: {:ok, User.t()} | :error
  def fetch(%{id: id}) do
    user =
      SignInCopy.read(
        fn -> Ash.get(User, id, actor: SystemActor.new()) end,
        fn -> SignInCopy.user(id) end
      )

    case user do
      {:ok, user} -> judge(user, id)
      user -> judge(user, id)
    end
  end

  defp judge(%User{is_super_admin: true, disabled: disabled} = user, _id) when disabled != true,
    do: {:ok, user}

  defp judge(other, id) do
    Logger.warning("User #{id} is not a super admin now, and was refused: #{said(other)}")
    :error
  end

  defp said(%User{}), do: "their account is an ordinary one, or turned off"
  defp said(other), do: inspect(other, limit: 5)

  @doc """
  Whether `user` is shown what belongs to the installation: a super admin where
  that is licensed (`:super_admin_bypass`), as on the Admin page.
  """
  @spec shown?(map() | nil) :: boolean()
  def shown?(%{is_super_admin: true}), do: Licensing.feature_enabled?(:super_admin_bypass)
  def shown?(_user), do: false
end
