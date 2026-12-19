defmodule Alternera.Intakes.Owners do
  @moduledoc """
  The owner's yes (plan 072): a condition beside a request's status, not a
  status. Each system a request names that has someone who decides about
  it (`Landscape.People.deciders/2`) is asked for a yes. A request is
  approved when every such system has one (`Intake.yeses`), or, for the
  systems that do not require one, when the builder gave a reason to go on
  without (`Intake.yes_waived`). A system with "Nothing is built without a
  yes" (`ExternalSystem.requires_yes`) needs its yes whatever the reason.

  Read as the system actor: the rule holds whoever asks.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.People

  @typedoc "One system the request names that someone decides about."
  @type ask :: %{
          system_id: String.t(),
          system: String.t(),
          decider: String.t(),
          decider_id: String.t(),
          required: boolean(),
          yes: map() | nil
        }

  @doc "Who is asked for a yes on `intake`, one entry per system with a decider."
  @spec asks(map()) :: {:ok, [ask()]} | {:error, term()}
  def asks(intake) do
    ids = for %{"id" => id} <- intake.systems || [], is_binary(id), do: id

    if ids == [] do
      {:ok, []}
    else
      actor = Alternera.SystemActor.new()

      with {:ok, deciders} <- People.deciders(intake.tenant_id, actor),
           {:ok, systems} <- systems(intake.tenant_id, ids) do
        {:ok,
         for system <- systems, person = Map.get(deciders, system.id), person != nil do
           %{
             system_id: system.id,
             system: system.name,
             decider: person.name,
             decider_id: person.id,
             required: system.requires_yes,
             yes: Map.get(intake.yeses || %{}, system.id)
           }
         end}
      end
    end
  end

  defp systems(tenant_id, ids) do
    ExternalSystem
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(:name)
    |> Ash.read(tenant: tenant_id, authorize?: false)
  end

  @doc """
  Whether `intake` may be approved: `:ok`, or `{:error, sentence}` naming
  the system whose yes is missing.
  """
  @spec approvable(map()) :: :ok | {:error, String.t()}
  def approvable(intake) do
    case asks(intake) do
      {:ok, asks} ->
        missing = Enum.filter(asks, &is_nil(&1.yes))
        required = Enum.filter(missing, & &1.required)

        cond do
          required != [] ->
            [ask | _] = required

            {:error,
             "#{ask.system} needs #{ask.decider}'s yes before anything is built against it"}

          missing != [] and not waived?(intake) ->
            [ask | _] = missing

            {:error,
             "#{ask.decider} has not said yes for #{ask.system}: ask, or give a reason to go on without"}

          true ->
            :ok
        end

      {:error, error} ->
        Logger.error("Requests: could not read who decides for #{intake.id}: #{inspect(error)}")
        {:error, "who decides about its systems could not be read"}
    end
  end

  defp waived?(%{yes_waived: %{"reason" => reason}}) when is_binary(reason),
    do: String.trim(reason) != ""

  defp waived?(_intake), do: false

  @doc """
  Records yeses given elsewhere (on the phone, in a meeting): `yeses` maps a
  system id to where the yes was given (nil for no note). Each system must be
  one `asks/1` lists for `intake`, so a yes is only kept from the person who
  decides. The builder or a tenant admin (`Submissions.plan/3`).
  """
  @spec record_yeses(map(), term(), %{String.t() => String.t() | nil}) ::
          {:ok, map()} | {:error, term()}
  def record_yeses(intake, _actor, yeses) when map_size(yeses) == 0, do: {:ok, intake}

  def record_yeses(intake, actor, yeses) do
    with {:ok, asks} <- asks(intake),
         :ok <- asked(asks, Map.keys(yeses)) do
      kept =
        Enum.reduce(yeses, intake.yeses || %{}, fn {system_id, note}, kept ->
          Map.put(kept, system_id, stamp(actor, %{"note" => note}))
        end)

      Submissions.plan(intake, actor, %{yeses: kept})
    end
  end

  defp asked(asks, system_ids) do
    case system_ids -- Enum.map(asks, & &1.system_id) do
      [] ->
        :ok

      [system_id | _] ->
        {:error, "no one who decides about #{system_id} is asked for a yes on this request"}
    end
  end

  @doc "Who did it and when, as the request page writes it: `map` with `by` and `at`."
  @spec stamp(term(), map()) :: map()
  def stamp(actor, map) do
    Map.merge(map, %{
      "by" => Submissions.user_name(actor),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
  end
end
