defmodule Alternera.Intakes.Owners do
  @moduledoc """
  The owner's yes (plan 072): a condition beside a request's status, not a
  status. Each system a request names that has someone who decides about
  it (`Landscape.People.deciders/2`) is asked for a yes. A request is
  approved when every such system has one (`Intake.yeses`), or, for the
  systems that do not require one, when the builder gave a reason to go on
  without (`Intake.yes_waived`). A system with "Nothing is built without a
  yes" (`ExternalSystem.requires_yes`) needs its yes whatever the reason.

  A yes is given to the request as it stood (`"at"`, and the revision it
  was given to as `"version"`). It counts while nothing the deciders decide
  about changed after it: from the request's `decision_version` on. A yes
  a later change made stale is kept as `earlier` ("Your yes of 3 Dec"),
  and the decider is asked again. The revision numbers are internal; a
  person sees the dates.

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
          yes: map() | nil,
          earlier: map() | nil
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
             yes: current(intake, Map.get(intake.yeses || %{}, system.id)),
             earlier: earlier(intake, Map.get(intake.yeses || %{}, system.id))
           }
         end}
      end
    end
  end

  @doc "Whether `yes` still counts: nothing it covers changed after it."
  @spec holds?(map(), map() | nil) :: boolean()
  def holds?(_intake, nil), do: false

  def holds?(intake, yes) do
    # A yes recorded without a version was given to the first one.
    (yes_version(yes) || 1) >= max(intake.decision_version || 0, 1)
  end

  @doc "The revision a yes was given to, or nil."
  def yes_version(%{"version" => version}) when is_integer(version), do: version
  def yes_version(_yes), do: nil

  defp current(intake, yes), do: if(holds?(intake, yes), do: yes)
  defp earlier(intake, yes), do: if(yes != nil and not holds?(intake, yes), do: yes)

  @removed_system "Removed system"

  @doc "The name a request shows for a system gone from the registry."
  @spec removed_system() :: String.t()
  def removed_system, do: @removed_system

  @doc """
  The request's systems as its flows name them, `%{id:, role:, name:}`
  (`Alternera.Intakes.FlowPath`): a system gone from the registry is
  named `removed_system/0`. A failed read is logged and names them so.
  """
  @spec flow_systems(map()) :: [map()]
  def flow_systems(intake) do
    entries = for %{"id" => id} = entry <- intake.systems || [], is_binary(id), do: entry

    names =
      case entries do
        [] ->
          %{}

        entries ->
          case systems(intake.tenant_id, Enum.map(entries, & &1["id"])) do
            {:ok, systems} ->
              Map.new(systems, &{&1.id, &1.name})

            {:error, error} ->
              Logger.error(
                "Reading the systems of request #{intake.id} failed: #{inspect(error)}"
              )

              %{}
          end
      end

    flow_systems(intake, names)
  end

  @doc """
  The request's systems as `flow_systems/1` gives them, named from `names`
  (a system id to its name) where the caller has read them already.
  """
  @spec flow_systems(map(), %{optional(String.t()) => String.t()}) :: [map()]
  def flow_systems(intake, names) do
    for %{"id" => id} = entry <- intake.systems || [],
        is_binary(id),
        do: %{id: id, role: entry["role"] || "other", name: Map.get(names, id, @removed_system)}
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
  The request's `yeses` with those given elsewhere (on the phone, in a
  meeting) added, for `Submissions.plan/3`: `given` maps a system id to
  where the yes was given (nil for no note). Each system must be one
  `asks/1` lists, so a yes is kept only where someone decides.
  """
  @spec with_yeses(map(), term(), %{String.t() => String.t() | nil}) ::
          {:ok, map()} | {:error, term()}
  def with_yeses(intake, actor, given) do
    with {:ok, asks} <- asks(intake) do
      case Map.keys(given) -- Enum.map(asks, & &1.system_id) do
        [] ->
          {:ok,
           Enum.reduce(given, intake.yeses || %{}, fn {system_id, note}, yeses ->
             yes = stamp(actor, %{"note" => note, "version" => intake.version})
             Map.put(yeses, system_id, yes)
           end)}

        [system_id | _] ->
          {:error, "nobody is asked for a yes for system #{system_id} on this request"}
      end
    end
  end

  @doc "`map` with who did it and when, as the request page writes it."
  @spec stamp(term(), map()) :: map()
  def stamp(actor, map) do
    Map.merge(map, %{
      "by" => Submissions.user_name(actor),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
  end
end
