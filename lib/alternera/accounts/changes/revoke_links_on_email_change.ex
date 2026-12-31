defmodule Alternera.Accounts.Changes.RevokeLinksOnEmailChange do
  @moduledoc """
  Revokes the links mailed to a user once their address is another: a
  password reset, a sign-in link, an invitation, a confirmation of an
  address. A link proves that whoever opens it reads the mailbox it was sent
  to, and that mailbox is no longer the account's.

  A resource-level change on every `User` update, so each way an address
  changes is covered: `:confirm_change`, the administrators' `:update` and
  `:claim_initial_setup`. It compares the stored record with the one before
  the update rather than asking the changeset: `:change_email` holds the
  new address back until it is confirmed, and then revokes nothing.

  Sessions stay: their token names the user, not the address. A link is told
  from a session by its row in `Accounts.Token`: a sign-in link, an
  invitation and a confirmation have a `purpose` of their own, and a
  password reset, stored under a session's purpose, has the action it is for
  in `extra_data` (`Changes.KeepTokenAct`).

  A revocation that fails rolls the change back.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Token

  @link_purposes ["magic_link", "confirm_new_user", "confirm_change"]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, user ->
      if same_address?(changeset, user), do: {:ok, user}, else: revoke(user)
    end)
  end

  # An atomic update has no record to compare with. No action that writes the
  # address is one; a future one is run as a plain update.
  @impl true
  def atomic(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :email),
      do: {:not_atomic, "revokes the links mailed to the address before"},
      else: {:ok, changeset}
  end

  # A record read without its address says nothing of the one before.
  defp same_address?(%{data: %{email: %Ash.NotLoaded{}}} = changeset, _user),
    do: not Ash.Changeset.changing_attribute?(changeset, :email)

  defp same_address?(%{data: %{email: before}}, %{email: now}),
    do: String.downcase(to_string(before)) == String.downcase(to_string(now))

  defp revoke(user) do
    result =
      Token
      |> Ash.Query.filter(
        purpose in ^@link_purposes or
          (purpose != "revocation" and fragment("(? \\? 'act')", extra_data))
      )
      |> Ash.bulk_update(
        :revoke_all_stored_for_subject,
        %{subject: AshAuthentication.user_to_subject(user)},
        strategy: [:atomic, :atomic_batches, :stream],
        context: %{private: %{ash_authentication?: true}},
        return_errors?: true,
        stop_on_error?: true
      )

    case result do
      %Ash.BulkResult{status: :success} ->
        {:ok, user}

      %Ash.BulkResult{errors: errors} ->
        Logger.error(
          "The links mailed to the address user #{user.id} had could not be revoked, so the " <>
            "address was not changed: #{inspect(errors)}"
        )

        {:error, Ash.Error.to_error_class(errors || "revoking the mailed links failed")}
    end
  end
end
