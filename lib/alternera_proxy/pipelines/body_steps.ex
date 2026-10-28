defmodule AlterneraProxy.Pipelines.BodySteps do
  @moduledoc """
  What a tenant's pipelines make of a body the proxy does not hold while
  the tenant has body transformations off: with the setting off the proxy
  holds no body for any pipeline, so each pipeline with a step that holds
  a body (`Runner.holding_body_steps?/2`, on either side) either fails that
  step with `body_unavailable` (`:refuse`, its Over the limit is anything
  but Bypass: `Runner.refuses_unheld?/1`) or skips its body steps and lets
  the body go on unchanged (`:bypass`).

  The pipelines list marks each such pipeline from `affected/2`, and the
  Tenant Settings tab lists them from `would_affect/2` before it turns the
  setting off. A pipeline without a holding body step is not affected and
  is left out.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Settings

  @type effect :: :refuse | :bypass

  @doc """
  The pipelines of `pipelines` (stored rows: their sections and
  `over_limit`) that the tenant's body transformations being off affects,
  as `%{pipeline_id => :refuse | :bypass}` (the id as a string). Empty
  while the tenant has body transformations on.
  """
  @spec affected(String.t() | nil, [map()]) :: %{String.t() => effect()}
  def affected(tenant_id, pipelines) when is_list(pipelines) do
    if Settings.body_transformations_enabled?(tenant_id) do
      %{}
    else
      would_affect(tenant_id, pipelines)
    end
  end

  @doc """
  The pipelines of `pipelines` that body transformations being off would
  affect, as `affected/2` maps them, whatever the tenant's setting is now:
  the Tenant Settings tab asks it before it turns the setting off, to list
  them in its confirmation.
  """
  @spec would_affect(String.t() | nil, [map()]) :: %{String.t() => effect()}
  def would_affect(tenant_id, pipelines) when is_list(pipelines) do
    Enum.reduce(pipelines, %{}, fn pipeline, acc ->
      case effect(tenant_id, pipeline) do
        nil -> acc
        effect -> Map.put(acc, id_of(pipeline), effect)
      end
    end)
  end

  @doc """
  What one stored pipeline's body steps make of a body not held: `:refuse`,
  `:bypass`, or nil when it has no step that holds a body (or cannot be
  prepared, which is logged). Whatever the tenant's setting: `affected/2`
  asks it only while body transformations are off, `would_affect/2` always.
  """
  @spec effect(String.t() | nil, map()) :: effect() | nil
  def effect(tenant_id, pipeline) when is_map(pipeline) do
    with {:ok, prepared} <- prepare(tenant_id, pipeline),
         true <-
           Runner.holding_body_steps?([prepared], :request_body) or
             Runner.holding_body_steps?([prepared], :response_body) do
      if Runner.refuses_unheld?(pipeline), do: :refuse, else: :bypass
    else
      _ -> nil
    end
  end

  # The recipe of `Validation.streaming/2`: the stored sections, atom keys.
  defp prepare(tenant_id, pipeline) do
    lists =
      Map.new(Flow.keys(), fn key ->
        nodes =
          case Map.get(pipeline, key, Map.get(pipeline, Atom.to_string(key))) do
            list when is_list(list) -> list
            _ -> []
          end

        {key, nodes}
      end)

    identity = %{
      tenant_id: tenant_id,
      pipeline_id: id_of(pipeline),
      pipeline_name: Map.get(pipeline, :name)
    }

    {:ok, Runner.prepare(lists, identity)}
  rescue
    error ->
      Logger.warning(
        "BodySteps: pipeline #{inspect(Map.get(pipeline, :id))} could not be prepared: " <>
          Exception.message(error)
      )

      {:error, error}
  end

  defp id_of(pipeline) do
    case Map.get(pipeline, :id) do
      nil -> nil
      id -> to_string(id)
    end
  end
end
