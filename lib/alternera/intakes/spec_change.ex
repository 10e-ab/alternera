defmodule Alternera.Intakes.SpecChange do
  @moduledoc """
  A request that changes a spec (`Intake.spec_id`), read against that
  spec: which spec it is, and which of the request's rows are its changes
  on top of the spec as the spec is now.

  The rules of what a request changes are the spec side's
  (`Alternera.Specs.Change`), so what is shown here is what building the
  request would write (`Intakes.Changes.LandInSpec`).

  `open_requests/3` is the other direction: the requests on their way to
  a spec, for the spec's page.
  """

  require Logger

  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Specs.Library
  alias Alternera.Specs.Spec

  @typedoc "A row of the request that differs from the spec, and how."
  @type row :: %{id: String.t(), name: String.t(), change: :added | :changed | :removed}

  @type changes :: %{
          systems: [row()],
          flows: [row()],
          data_rows: [row()],
          kept: [String.t()]
        }

  @doc """
  The spec a request changes, as `%{id:, name:}`; nil when it names none
  or the spec cannot be read (logged). Read within the tenant, past the
  policies: every member reads specs.
  """
  @spec spec(Intake.t()) :: %{id: String.t(), name: String.t()} | nil
  def spec(%Intake{spec_id: nil}), do: nil
  def spec(%Intake{spec: %Spec{id: id, name: name}}), do: %{id: id, name: name}

  def spec(%Intake{spec_id: id, tenant_id: tenant_id}) do
    case Ash.get(Spec, id, tenant: tenant_id, authorize?: false, not_found_error?: false) do
      {:ok, %Spec{name: name}} ->
        %{id: id, name: name}

      {:ok, nil} ->
        nil

      {:error, error} ->
        Logger.error("Intake: failed to read the spec #{id} of a request: #{inspect(error)}")
        nil
    end
  end

  @doc """
  The requests that change the spec `spec_id` and are still on their way
  (`Flow.open/0`: neither built nor declined), newest first, each with its
  type, the version of the type it was filled in against (its fields),
  its requester and its assignee.

  Read as `actor` (`Submissions.list/3`), so `Intake`'s policies decide
  what is read. A built request is not among them, changed since or not:
  what it changed is in the spec and in the spec's history.
  """
  @spec open_requests(String.t(), term(), String.t()) :: {:ok, [Intake.t()]} | {:error, term()}
  def open_requests(tenant_id, actor, spec_id) do
    with {:ok, requests} <-
           Submissions.list(tenant_id, actor, %{spec_id: spec_id, status: Flow.open()}) do
      Ash.load(requests, :intake_type_version, actor: actor, tenant: tenant_id)
    end
  end

  @doc """
  What the request changes in its spec, as the spec is now: per part the
  rows that building the request would add to the spec (`:added`), replace
  there (`:changed`) or remove from it (`:removed`), each `%{id, name,
  change}` (`id` a row's id, or a system's registry id), and `kept`, a
  sentence for each thing the spec would keep against the request (a row
  the request removed that the spec changed since, a removed system a flow
  of the spec still names).

  A row the request did not touch is in none of the lists, whatever the
  spec did to it since, and neither is a change the spec already has (the
  request was built and nothing changed after). A removed row is no longer
  among the request's rows: it is named here from the spec.

  `{:ok, nil}` for a request that names no spec, or whose spec is gone.
  """
  @spec landscape_changes(Intake.t()) :: {:ok, changes() | nil} | {:error, term()}
  def landscape_changes(%Intake{spec_id: nil}), do: {:ok, nil}

  def landscape_changes(%Intake{} = request) do
    own = %{systems: request.systems, flows: request.flows, data_rows: request.data_rows}

    case Library.pending_change(request.tenant_id, request.spec_id, own, request.spec_base) do
      {:ok, plan} ->
        {:ok,
         %{
           systems: part(plan, :systems),
           flows: part(plan, :flows),
           data_rows: part(plan, :data_rows),
           kept: plan.kept
         }}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, error} ->
        {:error, error}
    end
  end

  defp part(plan, part) do
    for {change, key} <- [added: :added, changed: :changed, removed: :removed],
        %{part: ^part} = item <- Map.fetch!(plan, key) do
      %{id: item.id, name: item.name, change: change}
    end
  end
end
