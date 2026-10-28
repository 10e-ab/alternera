defmodule AlterneraProxyWeb.PipelineWriteAccess do
  @moduledoc """
  Answers "may this signed-in user write pipelines in that tenant?" for
  the pages that offer a pipeline write.

  Writing a pipeline needs `tenant_admin`: an enabled tenant-admin membership, or
  the licensed super admin (`AlterneraProxy.Policies.SuperAdminCheck`, never
  the bare `is_super_admin` flag, which is an ordinary account's without the
  `super_admin_bypass` gate). Reading stays open to every member, so the pages
  render read-only for everyone else instead of offering controls the
  resource policy then refuses.

  The answer has three outcomes, as `AlterneraProxy.Accounts.TenantRole` has:

    * `:granted`
    * `:denied` — the user is not a tenant admin
    * `:unknown` — the membership could not be read

  `:unknown` renders like `:denied` (no write controls), but a refused event
  must not say "you don't have permission": the question was never answered.
  `refusal_message/2` keeps the two apart.
  """

  require Logger

  alias AlterneraProxy.Accounts.TenantRole
  alias AlterneraProxy.Policies.SuperAdminCheck

  @type t :: :granted | :denied | :unknown

  @doc """
  `memberships` is the user's enabled memberships from a read already made,
  passed by a LiveView mount (`:mount_memberships`); see "Answering from
  memberships already read" in `AlterneraProxy.Accounts.EffectiveRole`. An
  event handler passes nothing and reads the row again.
  """
  @spec check(struct() | nil, Ash.UUID.t() | String.t() | nil, [struct()] | nil) :: t()
  def check(user, tenant_id, memberships \\ nil)
  def check(nil, _tenant_id, _memberships), do: :denied
  def check(_user, nil, _memberships), do: :denied

  def check(user, tenant_id, memberships) do
    if SuperAdminCheck.match?(user, %{}, []) do
      :granted
    else
      # A failed read is logged by TenantRole.
      case TenantRole.tenant_admin(user, tenant_id, memberships) do
        {:ok, true} -> :granted
        {:ok, false} -> :denied
        {:error, _error} -> :unknown
      end
    end
  end

  @spec granted?(t()) :: boolean()
  def granted?(access), do: access == :granted

  @doc """
  What to tell the user whose write was refused. `action` completes "You
  don't have permission to …".
  """
  @spec refusal_message(:denied | :unknown, String.t()) :: String.t()
  def refusal_message(:denied, action), do: "You don't have permission to #{action}"

  def refusal_message(:unknown, _action),
    do: "Your permissions could not be checked. Please try again."

  @doc """
  Logs a refused write. `source` names the page and event, for example
  `"PipelinesLive delete"`.
  """
  @spec log_refusal(String.t(), struct() | nil, term(), :denied | :unknown) :: :ok
  def log_refusal(source, user, tenant_id, access) do
    reason =
      case access do
        :denied -> "user is not a tenant admin"
        :unknown -> "the user's role could not be determined"
      end

    Logger.warning(
      "#{source} refused for user #{inspect(user && user.id)} in tenant " <>
        "#{inspect(tenant_id)}: #{reason}"
    )
  end
end
