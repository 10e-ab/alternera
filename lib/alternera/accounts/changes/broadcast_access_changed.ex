defmodule Alternera.Accounts.Changes.BroadcastAccessChanged do
  @moduledoc """
  Tells a user's mounted LiveViews that what they may do has changed.

  A LiveView decides at mount what the user may see and do: the tenant it
  admits them to, the role it reads, whether values are masked, whether the
  user is a super admin. None of that is asked again while the socket stays
  connected, so a demoted admin, a removed or disabled member, or a member of
  a tenant that was just disabled kept every control the page offered them
  until they happened to reload. `AlterneraWeb.LiveUserAuth` subscribes
  connected LiveViews to `"user_status:<id>"`; on `:access_changed` it reloads
  the page, which runs every check again.

  Options:

    * `subject: :membership` — the record is a `UserTenantMembership`; tells
      its user when its role, `disabled` or `view_unmasked` changes, and when
      it is destroyed.
    * `subject: :user` — the record is a `User`; tells them when
      `is_super_admin` changes. (Disabling a user is
      `LogOutEverywhereOnDisable`'s, which signs them out instead.)
    * `subject: :tenant` — the record is a `Tenant`; tells every member
      and guest when its `disabled` flag or what it masks changes. The monitor
      and the search page read the mask lists when they mount, so a value the
      tenant started masking stayed in clear on an open page.

  The actor who made the change is not told: it is their own page that
  saved it, and reloading it under them would lose their place.

  A broadcast failure is logged and never fails the action: the change has
  been made, and every entry point checks it on the next request.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.UserTenantMembership

  @membership_fields [:role, :disabled, :view_unmasked]

  # What a reader sees masked, and whether they may filter on it.
  @tenant_fields [
    :disabled,
    :mask_headers,
    :mask_query_params,
    :mask_body_patterns,
    :allow_filter_on_masked_data
  ]

  @impl true
  def init(opts) do
    if opts[:subject] in [:membership, :user, :tenant] do
      {:ok, opts}
    else
      {:error, "subject must be :membership, :user or :tenant, got: #{inspect(opts[:subject])}"}
    end
  end

  @impl true
  def change(changeset, opts, context) do
    actor_id = context.actor && Map.get(context.actor, :id)

    if relevant?(changeset, opts[:subject]) do
      Ash.Changeset.after_action(changeset, fn _changeset, record ->
        record
        |> user_ids(opts[:subject])
        |> Enum.reject(&(&1 == actor_id))
        |> Enum.each(&broadcast/1)

        {:ok, record}
      end)
    else
      changeset
    end
  end

  # Only an after-action hook is added, which an atomic action runs as well.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp relevant?(%{action_type: :destroy}, :membership), do: true

  defp relevant?(changeset, :membership),
    do: Enum.any?(@membership_fields, &Ash.Changeset.changing_attribute?(changeset, &1))

  defp relevant?(changeset, :user),
    do: Ash.Changeset.changing_attribute?(changeset, :is_super_admin)

  defp relevant?(changeset, :tenant),
    do: Enum.any?(@tenant_fields, &Ash.Changeset.changing_attribute?(changeset, &1))

  defp user_ids(membership, :membership), do: [membership.user_id]
  defp user_ids(user, :user), do: [user.id]

  defp user_ids(tenant, :tenant) do
    UserTenantMembership
    |> Ash.Query.set_context(%{include_guests: true})
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.Query.select([:user_id])
    |> Ash.read(authorize?: false, tenant: tenant.id)
    |> case do
      {:ok, memberships} ->
        Enum.map(memberships, & &1.user_id)

      {:error, error} ->
        Logger.error(
          "Could not read the members of tenant #{tenant.id} to tell their pages its " <>
            "disabled flag changed: #{inspect(error)}"
        )

        []
    end
  end

  defp broadcast(user_id) do
    if Process.whereis(Alternera.PubSub) do
      case Phoenix.PubSub.broadcast(
             Alternera.PubSub,
             "user_status:#{user_id}",
             :access_changed
           ) do
        :ok ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to broadcast an access change to user #{user_id}: #{inspect(error)}"
          )
      end
    else
      # Console contexts start only the repo; there are no connected pages.
      Logger.warning(
        "PubSub not running; skipped the access-change broadcast for user #{user_id}"
      )
    end
  end
end
