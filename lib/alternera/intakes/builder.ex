defmodule Alternera.Intakes.Builder do
  @moduledoc """
  Who builds a request, and so reads its plan (`analysis`, `decisions`, the
  hand-over not sent yet): the assignee, and whoever may build in the tenant
  (a tenant admin or a developer). Nobody builds a draft.
  """

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Intakes.Intake

  @doc "Whether `user` builds `request`."
  @spec builder?(Intake.t(), term()) :: boolean()
  def builder?(request, user), do: builder?(request, user, &can_build?/2)

  @doc """
  `builder?/2` with the question of the role answered by
  `can_build.(user, tenant_id)`, for a caller with many requests of one
  tenant.
  """
  @spec builder?(Intake.t(), term(), (term(), String.t() -> boolean())) :: boolean()
  def builder?(%{status: :draft}, _user, _can_build), do: false

  def builder?(request, %{id: id} = user, can_build) when is_binary(id),
    do: request.assignee_id == id or can_build.(user, request.tenant_id)

  def builder?(_request, _no_user, _can_build), do: false

  @doc "Whether `user` may build in the tenant, by their role there."
  @spec can_build?(term(), String.t()) :: boolean()
  def can_build?(user, tenant_id) do
    # A failed read is logged by EffectiveRole and answers no.
    case EffectiveRole.fetch(user, tenant_id, nil) do
      {:ok, role} -> role in [:super_admin, :tenant_admin, :developer]
      {:error, _error} -> false
    end
  end
end
