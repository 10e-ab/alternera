defmodule Alternera.Intakes.MigrationProposal do
  @moduledoc """
  Says in a spec what an accepted difference of a migration
  (`Testing.MigrationFinding`) means: as a scenario that the migration's
  request adds (`Intakes.ScenarioChanges`), so it gets the request's approval,
  and reaches the spec when the request is built. Nothing is written into the
  spec here.

  A migration that belongs straight to a spec gets a request for it first, a
  draft, and belongs to that from then on.
  """

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Specs.ScenarioRows
  alias Alternera.Testing.MigrationFinding

  @doc "Whether what the migration does can be proposed: `unit`'s request and its spec loaded."
  @spec possible?(MigrationUnit.t()) :: boolean()
  def possible?(%{request: %{spec_id: spec_id}}), do: spec_id != nil
  def possible?(%{spec_id: spec_id}), do: spec_id != nil

  @doc """
  Adds `text` to the migration's request, for `finding`: `{:ok, request}`, or
  `{:error, sentence}` (logged).
  """
  @spec propose(MigrationUnit.t(), MigrationFinding.t(), String.t(), term()) ::
          {:ok, Intake.t()} | {:error, String.t()}
  def propose(unit, finding, text, actor) do
    why = "Accepted in the migration #{unit.name}."

    with :ok <- accepted(finding),
         {:ok, request} <- request(unit, actor),
         {:ok, request} <- ScenarioChanges.add(request, actor, %{text: text, why: why}),
         %{"id" => row_id} = List.last(request.scenario_changes),
         {:ok, _finding} <-
           finding
           |> Ash.Changeset.for_update(:propose, %{proposed_row_id: row_id},
             actor: actor,
             tenant: unit.tenant_id
           )
           |> Ash.update() do
      {:ok, request}
    else
      {:error, error} ->
        Logger.warning(
          "Migration #{unit.id}: difference #{finding.id} was not proposed: #{inspect(error)}"
        )

        {:error, ScenarioChanges.error_message(error)}
    end
  end

  @doc """
  Takes what was proposed for `finding` off the request again, unless it was
  built since. `:ok`, or `{:error, sentence}` (logged).
  """
  @spec withdraw(MigrationUnit.t(), MigrationFinding.t(), term()) :: :ok | {:error, String.t()}
  def withdraw(_unit, %{proposed_row_id: nil}, _actor), do: :ok
  def withdraw(%{request_id: nil}, _finding, _actor), do: :ok

  def withdraw(unit, %{proposed_row_id: row_id}, actor) do
    with {:ok, %Intake{} = request} <- Submissions.get(unit.tenant_id, actor, unit.request_id),
         %{} = row <- Enum.find(request.scenario_changes, &(&1["id"] == row_id)),
         false <- ScenarioRows.landed?(row),
         {:ok, _request} <- ScenarioChanges.drop(request, actor, row_id) do
      :ok
    else
      # Gone, or in the spec already.
      nothing when nothing in [nil, true, {:ok, nil}] ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Migration #{unit.id}: the proposal #{row_id} was not withdrawn: #{inspect(error)}"
        )

        {:error, ScenarioChanges.error_message(error)}
    end
  end

  @doc """
  Decides `finding`: `:accepted`, `:ignored` or `:open` again. What was proposed
  for it is withdrawn first. `{:ok, finding}`, or `{:error, sentence}` (logged).
  """
  @spec decide(MigrationUnit.t(), MigrationFinding.t(), atom() | String.t(), term()) ::
          {:ok, MigrationFinding.t()} | {:error, String.t()}
  def decide(unit, finding, status, actor) do
    with :ok <- withdraw(unit, finding, actor) do
      finding
      |> Ash.Changeset.for_update(:decide, %{status: status},
        actor: actor,
        tenant: unit.tenant_id
      )
      |> Ash.update()
      |> case do
        {:ok, finding} ->
          {:ok, finding}

        {:error, error} ->
          Logger.warning(
            "The difference #{finding.id} was not decided: #{ErrorMessage.detailed(error)}"
          )

          {:error, ErrorMessage.human(error)}
      end
    end
  end

  defp accepted(%{status: :accepted, proposed_row_id: nil}), do: :ok
  defp accepted(%{status: :accepted}), do: {:error, "It is proposed already."}
  defp accepted(_finding), do: {:error, "Accept the new way first."}

  defp request(%{request_id: nil, spec_id: nil}, _actor),
    do: {:error, "The migration belongs to no request or spec."}

  defp request(%{request_id: nil} = unit, actor) do
    with {:ok, type} <- type(unit.tenant_id, actor),
         {:ok, request} <-
           Submissions.start(
             unit.tenant_id,
             actor,
             type.id,
             "What the migration of #{unit.name} changes",
             %{},
             spec_id: unit.spec_id
           ),
         {:ok, _unit} <-
           unit
           |> Ash.Changeset.for_update(:update, %{request_id: request.id, spec_id: nil},
             actor: actor,
             tenant: unit.tenant_id
           )
           |> Ash.update() do
      {:ok, request}
    end
  end

  defp request(unit, actor) do
    with {:ok, nil} <- Submissions.get(unit.tenant_id, actor, unit.request_id),
         do: {:error, "The request is gone."}
  end

  # The type for changing something that is here, where the tenant has it.
  defp type(tenant_id, actor) do
    with {:ok, types} <- Types.list(tenant_id, actor) do
      types
      |> Enum.filter(&(is_nil(&1.archived_at) and &1.current_version > 0))
      |> Enum.sort_by(&{&1.default_key != "flow_change", &1.name})
      |> case do
        [type | _] -> {:ok, type}
        [] -> {:error, "The tenant has no type of request to start one with."}
      end
    end
  end
end
