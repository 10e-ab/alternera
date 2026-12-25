defmodule AlterneraWeb.TenantAdminAccess do
  @moduledoc """
  Answers "is this signed-in user a tenant admin of that tenant?" for an
  event handler whose write is a tenant admin's and not a developer's:
  the tenant's trust settings. `AlterneraWeb.PipelineWriteAccess` answers
  the wider question, which a developer passes.

  The outcomes are `PipelineWriteAccess`'s, so its `refusal_message/2`
  words a refusal: `:granted` (a tenant admin or the licensed super
  admin, by the effective role, `Alternera.Accounts.EffectiveRole`),
  `:denied`, and `:unknown` when the membership could not be read, which
  refuses without saying the user lacks permission.
  """

  alias Alternera.Accounts.EffectiveRole

  @spec check(struct() | nil, Ash.UUID.t() | String.t() | nil) ::
          AlterneraWeb.PipelineWriteAccess.t()
  def check(user, tenant_id) do
    # A failed read is logged by EffectiveRole.
    case EffectiveRole.fetch(user, tenant_id) do
      {:ok, role} when role in [:tenant_admin, :super_admin] -> :granted
      {:ok, _role} -> :denied
      {:error, _reason} -> :unknown
    end
  end

  @doc "Why a refusal happened, for its log line."
  @spec reason(:denied | :unknown) :: String.t()
  def reason(:denied), do: "user is not a tenant admin"
  def reason(:unknown), do: "the user's role could not be determined"
end
