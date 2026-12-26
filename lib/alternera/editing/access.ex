defmodule Alternera.Editing.Access do
  @moduledoc """
  Who may do what in an editing session (`Editing.Session`).

  Editing a document needs the role that saving it needs: a pipeline
  `tenant_admin`, a test `tenant_admin` or `developer` (the licensed super
  admin passes both). Watching needs any role in the tenant. The role is
  the effective one (`Accounts.EffectiveRole`): a user's membership,
  lowered to an API key's role for an agent. The session asks again on
  every operation, as Save does today, so a demotion reaches an editor
  that is already open.

  `:unknown` (the membership could not be read) is refused like `:denied`
  but reported differently, as `AlterneraWeb.PipelineWriteAccess`
  does.
  """

  alias Alternera.Accounts.EffectiveRole

  @type kind :: :pipeline | :test | :api_definition | :request_draft
  @type t :: :granted | :denied | :unknown

  @editors %{
    pipeline: [:tenant_admin, :developer],
    test: [:tenant_admin, :developer],
    api_definition: [:tenant_admin, :developer],
    request_draft: [:tenant_admin, :developer]
  }

  @doc "Whether `actor` may edit a document of `kind` in the tenant."
  @spec edit(kind(), term(), String.t()) :: t()
  def edit(kind, actor, tenant_id) do
    case EffectiveRole.fetch(actor, tenant_id) do
      {:ok, :super_admin} -> :granted
      {:ok, role} -> if role in Map.fetch!(@editors, kind), do: :granted, else: :denied
      {:error, _reason} -> :unknown
    end
  end

  @doc "Whether `actor` may watch a document in the tenant: any role."
  @spec watch(term(), String.t()) :: t()
  def watch(actor, tenant_id) do
    case EffectiveRole.fetch(actor, tenant_id) do
      {:ok, nil} -> :denied
      {:ok, _role} -> :granted
      {:error, _reason} -> :unknown
    end
  end
end
