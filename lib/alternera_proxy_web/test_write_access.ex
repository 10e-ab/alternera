defmodule AlterneraProxyWeb.TestWriteAccess do
  @moduledoc """
  Answers "may this signed-in user create tests in that tenant?" for the
  pages that offer to create a mock, a spy or a probe.

  Creating a test needs `tenant_admin` or `test_admin`: an enabled membership
  in one of those roles, or the licensed super admin
  (`AlterneraProxy.Policies.SuperAdminCheck`, never the bare `is_super_admin`
  flag, which is an ordinary account's without the `super_admin_bypass`
  gate). A `log_viewer` sees recorded traffic masked, while a mock built from
  an exchange stores the real response and serves it, and a mock changes what
  live traffic receives. Reading tests stays open to every member, so the
  pages leave the create controls out for everyone else instead of offering
  controls the resource policy then refuses.

  The role is read through `AlterneraProxy.Accounts.EffectiveRole`, which is
  where the super-admin gate and the enabled-membership rule live. The answer
  has three outcomes, the same as `AlterneraProxyWeb.PipelineWriteAccess`:

    * `:granted`
    * `:denied` — the user holds neither role
    * `:unknown` — the membership could not be read

  `:unknown` renders like `:denied` (no create controls), but a refused event
  must not say "you don't have permission": the question was never answered.
  `refusal_message/2` keeps the two apart.
  """

  require Logger

  alias AlterneraProxy.Accounts.EffectiveRole

  @type t :: :granted | :denied | :unknown

  @writer_roles [:super_admin, :tenant_admin, :test_admin]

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
    # A failed read is logged by EffectiveRole.
    case EffectiveRole.fetch(user, tenant_id, memberships) do
      {:ok, role} when role in @writer_roles -> :granted
      {:ok, _role} -> :denied
      {:error, _error} -> :unknown
    end
  end

  @spec granted?(t()) :: boolean()
  def granted?(access), do: access == :granted

  @doc """
  What to tell the user whose create was refused. `action` completes "You
  don't have permission to …".
  """
  @spec refusal_message(:denied | :unknown, String.t()) :: String.t()
  def refusal_message(:denied, action), do: "You don't have permission to #{action}"

  def refusal_message(:unknown, _action),
    do: "Your permissions could not be checked. Please try again."

  @doc """
  Logs a refused create. `source` names the page and event, for example
  `"TestsLive /tests/new"`.
  """
  @spec log_refusal(String.t(), struct() | nil, term(), :denied | :unknown) :: :ok
  def log_refusal(source, user, tenant_id, access) do
    reason =
      case access do
        :denied -> "user is neither a tenant admin nor a test admin"
        :unknown -> "the user's role could not be determined"
      end

    Logger.warning(
      "#{source} refused for user #{inspect(user && user.id)} in tenant " <>
        "#{inspect(tenant_id)}: #{reason}"
    )
  end
end
