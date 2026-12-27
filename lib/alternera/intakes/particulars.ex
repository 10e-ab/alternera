defmodule Alternera.Intakes.Particulars do
  @moduledoc """
  A request's particulars, saved together from its page's Edit: the
  builder, the name, the one-sentence purpose, the day it is wanted by and
  its priority (`keys/0`).

  `save/4` writes only what differs from what Edit was opened with, in one
  transaction and through the request's own actions: the builder through
  `:assign`, the rest through `:edit` before the first submit and as a
  version after it (`Intakes.Versions.write/4`), so the policies, the
  history and the tasks are what they are for any other change.

  The request is read again under a row lock first. A particular someone
  else changed since Edit was opened is not written over: the save is
  refused with what it says now, and nothing is written. A change of
  anything else on the request is no reason to refuse.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Errors.ParticularsChanged
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions

  @answers ~w(desired_date priority)
  @keys ~w(assignee_id title description) ++ @answers

  @type values :: %{String.t() => String.t() | nil}

  @doc "The particulars, by key: the two last are answers of the request."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "What a request's particulars say."
  @spec read(Intake.t()) :: values()
  def read(%Intake{} = intake) do
    Map.new(@keys, fn
      key when key in @answers -> {key, blank(Map.get(intake.answers || %{}, key))}
      "assignee_id" -> {"assignee_id", intake.assignee_id}
      "title" -> {"title", intake.title}
      "description" -> {"description", blank(intake.description)}
    end)
  end

  @doc """
  Saves `wanted` (some of `keys/0`), where it differs from `opened` (what
  `read/1` gave when Edit was opened), as `actor`. `{:error, {:changed,
  now}}` names the particulars that someone else changed meanwhile, with
  what they say now.
  """
  @spec save(Intake.t(), term(), values(), values()) ::
          {:ok, Intake.t()} | {:error, {:changed, values()} | term()}
  def save(%Intake{} = intake, actor, opened, wanted) do
    case Map.filter(wanted, fn {key, value} -> key in @keys and value != opened[key] end) do
      changes when changes == %{} ->
        {:ok, intake}

      changes ->
        Intake
        |> Ash.transact(fn -> write_all(intake, actor, opened, changes) end)
        |> outcome()
    end
  end

  # Bare on success: `Ash.transact/3` wraps it in `:ok` itself, and rolls
  # back on an error tuple.
  defp write_all(intake, actor, opened, changes) do
    with {:ok, held} <- lock(intake, actor),
         :ok <- unchanged(held, opened, changes),
         {:ok, held} <- assign(held, actor, changes),
         {:ok, saved} <- write(held, actor, Map.delete(changes, "assignee_id")),
         do: saved
  end

  defp outcome({:ok, saved}), do: {:ok, saved}

  defp outcome({:error, error}) do
    case Enum.find(
           [error | List.wrap(Map.get(error, :errors))],
           &is_struct(&1, ParticularsChanged)
         ) do
      %{now: now} -> {:error, {:changed, now}}
      nil -> {:error, error}
    end
  end

  # The lock is taken on its own, and the request then read as the actor
  # reads it anywhere.
  defp lock(%{id: id, tenant_id: tenant_id}, actor) do
    locked =
      Intake
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one(authorize?: false, tenant: tenant_id)

    with {:ok, %Intake{}} <- locked,
         {:ok, %Intake{} = held} <- Submissions.get(tenant_id, actor, id) do
      {:ok, held}
    else
      {:ok, nil} ->
        {:error, "the request is not there any more"}

      {:error, error} ->
        Logger.error("Intakes: failed to read #{id} for its Edit: #{inspect(error)}")
        {:error, error}
    end
  end

  defp unchanged(held, opened, changes) do
    now = read(held)

    case Map.filter(now, fn {key, value} -> is_map_key(changes, key) and value != opened[key] end) do
      moved when moved == %{} -> :ok
      moved -> {:error, ParticularsChanged.exception(now: moved)}
    end
  end

  defp assign(held, actor, %{"assignee_id" => id}) do
    # The action's own record lacks what the request was read with.
    with {:ok, _assigned} <- Submissions.assign(held, actor, id),
         do: Submissions.get(held.tenant_id, actor, held.id)
  end

  defp assign(held, _actor, _changes), do: {:ok, held}

  defp write(held, _actor, changes) when changes == %{}, do: {:ok, held}

  defp write(%{version: version} = held, actor, changes) when version > 0 do
    parts = Map.new(Versions.parts(), fn {key, attribute} -> {to_string(attribute), key} end)
    values = Map.new(changes, fn {key, value} -> {Map.get(parts, key, key), value} end)

    with {:ok, %{intake: saved}} <- Versions.write(held, actor, values), do: {:ok, saved}
  end

  defp write(held, actor, changes) do
    {answers, parts} = Map.split(changes, @answers)

    attrs =
      Map.new(parts, fn
        {"title", title} -> {:title, title}
        {"description", description} -> {:description, description}
      end)

    attrs =
      if answers == %{},
        do: attrs,
        else: Map.put(attrs, :answers, Map.merge(held.answers || %{}, answers))

    Submissions.save(held, actor, attrs)
  end

  defp blank(""), do: nil
  defp blank(value), do: value
end
