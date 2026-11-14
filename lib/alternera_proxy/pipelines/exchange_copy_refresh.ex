defmodule AlterneraProxy.Pipelines.ExchangeCopyRefresh do
  @moduledoc """
  Takes again the copies of connected exchanges taken before copies held
  all a preview reads (`ExchangeSnapshot.current_recording?/1`), so that a
  pipeline connected before then still previews from its full recording
  once retention deletes the exchange.

  A boot task (`AlterneraProxy.Application`, off in test where a boot task
  would write outside the sandbox) runs it once per start. It finds the
  pipelines whose copy has an older `"recording_version"` and runs
  `Pipeline`'s `:refresh_exchange_copy` on each as the system actor, which
  builds the copy again from the exchange and its calls. Only a copy whose
  exchange is still stored is selected: one whose exchange retention
  deleted keeps its old version and stays as it is, and selecting it would
  read and log it again on every start. A copy taken today is skipped too,
  so a second run reads one query and writes nothing.
  """

  require Logger

  import Ecto.Query

  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor

  @type summary :: %{refreshed: non_neg_integer(), failed: non_neg_integer()}

  @doc """
  Refreshes every stale copy (see the module doc) and returns how many
  were taken again and how many failed (each failure logged).
  """
  @spec run() :: summary()
  def run do
    version = ExchangeSnapshot.recording_version()

    stale =
      from(p in "pipelines",
        as: :pipeline,
        where:
          not is_nil(p.source_exchange_id) and not is_nil(p.linked_exchange_snapshot) and
            fragment(
              "coalesce((?->>'recording_version')::integer, 0) < ?",
              p.linked_exchange_snapshot,
              ^version
            ) and
            exists(
              from(e in "http_exchanges",
                where: e.id == parent_as(:pipeline).source_exchange_id,
                where: e.tenant_id == parent_as(:pipeline).tenant_id,
                select: 1
              )
            ),
        select: {type(p.id, :binary_id), type(p.tenant_id, :binary_id)}
      )
      |> Repo.all()

    summary =
      Enum.reduce(stale, %{refreshed: 0, failed: 0}, fn {id, tenant_id}, acc ->
        case refresh(id, tenant_id) do
          :ok -> %{acc | refreshed: acc.refreshed + 1}
          :error -> %{acc | failed: acc.failed + 1}
        end
      end)

    if stale != [],
      do: Logger.info("Exchange copies of connected pipelines taken again: #{inspect(summary)}")

    summary
  end

  defp refresh(id, tenant_id) do
    actor = SystemActor.new()

    with {:ok, %Pipeline{} = pipeline} <- Ash.get(Pipeline, id, actor: actor, tenant: tenant_id),
         {:ok, _refreshed} <-
           pipeline
           |> Ash.Changeset.for_update(:refresh_exchange_copy, %{},
             actor: actor,
             tenant: tenant_id
           )
           |> Ash.update() do
      :ok
    else
      other ->
        Logger.error(
          "Pipeline #{id}: failed to take the copy of its connected exchange again: " <>
            inspect(other)
        )

        :error
    end
  end
end
