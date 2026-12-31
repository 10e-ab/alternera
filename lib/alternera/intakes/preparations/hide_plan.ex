defmodule Alternera.Intakes.Preparations.HidePlan do
  @moduledoc """
  Empties the plan of every request a JSON:API read answers with to somebody
  who does not build it (`Intakes.Builder`), as the page and the MCP tools
  do. On `:api_read` and `:api_get` only: the primary `:read` stays whole,
  since what writes a request reads it there.
  """

  use Ash.Resource.Preparation

  alias Alternera.Intakes.Builder

  @plan [:analysis, :decisions, :handover_draft]

  @impl true
  def prepare(query, _opts, context) do
    actor = context.actor

    query
    |> Ash.Query.ensure_selected([:status, :assignee_id, :tenant_id])
    |> Ash.Query.after_action(fn
      _query, [] ->
        {:ok, []}

      _query, [%{tenant_id: tenant_id} | _] = requests ->
        # One tenant per read, so one read of the role.
        can_build? = match?(%{id: _}, actor) and Builder.can_build?(actor, tenant_id)
        {:ok, Enum.map(requests, &hide(&1, actor, can_build?))}
    end)
  end

  defp hide(request, actor, can_build?) do
    if system?(actor) or Builder.builder?(request, actor, fn _user, _tenant -> can_build? end),
      do: request,
      else: struct(request, Map.new(@plan, &{&1, nil}))
  end

  defp system?(%{system: true}), do: true
  defp system?(_actor), do: false
end
