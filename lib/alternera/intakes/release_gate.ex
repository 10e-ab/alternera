defmodule Alternera.Intakes.ReleaseGate do
  @moduledoc """
  A release built against a request whose change waits for a decider's
  yes cannot be made live. Work goes on while a version waits (the
  pipeline is saved, tested and released), but activating a release whose
  pipelines are linked to such a request is refused until the yes is given
  (`Pipelines.Releases.activate/3`, `Pipelines.EnvironmentReleases.activate/4`).

  A pipeline is built against the revision its link names
  (`IntakeLink.built_version`), else the revision the request was marked
  built as of. It waits when that revision is at or after the request's
  `decision_version` (it includes the change that asked the deciders
  again) and the request is not approvable as it stands
  (`Intakes.Owners.approvable/1`). A link from before the first submit
  names no revision and holds nothing up.

  Read as the system actor: the rule holds whoever activates.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Owners

  @typedoc "One request a release waits on."
  @type wait :: %{
          intake_id: String.t(),
          title: String.t(),
          version: pos_integer(),
          reason: String.t()
        }

  @doc """
  `:ok`, or `{:error, {:waits_for_yes, [wait]}}` naming each request whose
  unapproved version the pipelines in `pipeline_ids` are built against.
  """
  @spec check(String.t(), [String.t()]) :: :ok | {:error, {:waits_for_yes, [wait()]}}
  def check(_tenant_id, []), do: :ok

  def check(tenant_id, pipeline_ids) do
    case waits(tenant_id, pipeline_ids) do
      [] -> :ok
      waits -> {:error, {:waits_for_yes, waits}}
    end
  end

  @doc "The requests the pipelines wait on, as `check/2` finds them (empty when none)."
  @spec waits(String.t(), [String.t()]) :: [wait()]
  def waits(tenant_id, pipeline_ids) do
    ids = Enum.flat_map(pipeline_ids, &uuid/1)

    IntakeLink
    |> Ash.Query.filter(kind == :pipeline and target_id in ^ids)
    |> Ash.Query.load(:intake)
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, links} ->
        links
        |> Enum.group_by(& &1.intake_id)
        |> Enum.flat_map(fn {_id, links} -> wait(links) end)
        |> Enum.sort_by(& &1.title)

      {:error, error} ->
        Logger.error(
          "Releases: failed to read the requests of #{inspect(pipeline_ids)}: #{inspect(error)}"
        )

        []
    end
  end

  defp wait([%{intake: %Intake{} = intake} | _] = links) do
    built =
      links
      |> Enum.map(&(&1.built_version || intake.built_version))
      |> Enum.reject(&is_nil/1)
      |> Enum.max(fn -> nil end)

    with true <- is_integer(built) and built >= intake.decision_version,
         {:error, reason} <- Owners.approvable(intake) do
      [%{intake_id: intake.id, title: intake.title, version: built, reason: reason}]
    else
      _ -> []
    end
  end

  defp wait(_links), do: []

  @doc "The words for a refusal: each request and why it waits."
  @spec text([wait()]) :: String.t()
  def text(waits) do
    "it is built against " <>
      Enum.map_join(waits, "; ", fn wait ->
        "a change of \"#{wait.title}\" that waits: #{wait.reason}"
      end)
  end

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> [id]
      :error -> []
    end
  end
end
