defmodule Alternera.Intakes.DraftCalls do
  @moduledoc """
  A request's drafts seen along the calls between pipelines: which of them a
  send through a pipeline runs, and which pipelines a draft of a private one
  can be sent through.

  A send that names a request (`auth_info.request_draft`) runs all its
  drafts, each in place of its pipeline, and what has no draft as it is
  served (`Pipelines.Engine`). So a request that drafts only a private
  pipeline is tried by a request to the main flow that calls it, at any
  depth. The calls are followed as the run follows them
  (`Pipelines.CalledDrafts`): through the draft where there is one, else
  through what is served. A draft that is switched off runs nothing and
  calls nothing. A callee whose name a script builds at run time cannot be
  seen.

  Drafts and pipelines are read as the viewer, so one they may not read is
  not named. What is served, which only decides who calls whom, is the
  engine's own list.

  A saved private pipeline is tried the same way with no request
  (`saved_main_flows/4`), and `revision_run/4` says which of its revisions
  such a send runs, which release control can make another than the saved one.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Pipelines.CalledDrafts
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.RequestDraft

  @typedoc "A pipeline whose draft runs."
  @type drafted :: %{id: String.t(), name: String.t()}

  @typedoc """
  An open request whose drafts a send through a pipeline runs: `own?`,
  whether one is that pipeline's, `called`, those it reaches, and `around`,
  the request's drafts that run too when the request goes through them: of
  pipelines that may wrap it (`Pipelines.Nesting`), and what those reach.
  """
  @type offer :: %{
          id: String.t(),
          title: String.t(),
          own?: boolean(),
          called: [drafted()],
          around: [drafted()]
        }

  @doc """
  The open requests that hold a draft of `pipeline_id` or of a pipeline it
  calls, by title, read as `actor`. `environment_id` is the environment the
  send runs in, nil for Live. An error is logged.
  """
  @spec offers(String.t(), String.t() | nil, term(), String.t()) ::
          {:ok, [offer()]} | {:error, term()}
  def offers(pipeline_id, environment_id, actor, tenant_id) do
    with {:ok, entries} <- Drafts.in_open_requests(actor, tenant_id) do
      served = if entries == [], do: [], else: served(tenant_id, environment_id)

      {:ok,
       entries
       |> Enum.chunk_by(& &1.request.id)
       |> Enum.flat_map(&offer(&1, pipeline_id, served))}
    end
  end

  defp offer([%{request: request} | _] = entries, pipeline_id, served) do
    drafts = drafts(entries)
    own? = Enum.any?(entries, &(&1.pipeline.id == pipeline_id))

    # Its own draft, or what is served of it. With neither it does not run.
    caller =
      if own?,
        do: Map.get(drafts, pipeline_id),
        else: Enum.find(served, &(to_string(&1.id) == pipeline_id))

    called = reached(caller, entries, drafts, served)

    if own? or called != [],
      do: [
        %{
          id: request.id,
          title: request.title,
          own?: own?,
          called: called,
          around: around(caller, entries, drafts, served) -- called
        }
      ],
      else: []
  end

  defp around(nil, _entries, _drafts, _served), do: []

  defp around(pipeline, entries, drafts, served) do
    others = without(served, entries)
    own = to_string(pipeline.id)

    ids =
      for %{pipeline: wrapper} <- Nesting.wrappers(pipeline, Map.values(drafts) ++ others),
          id <- [to_string(wrapper.id) | CalledDrafts.reachable(wrapper, drafts, others)],
          id != own and is_map_key(drafts, id),
          uniq: true,
          do: id

    named(ids, entries)
  end

  @doc """
  The main flows a send can reach pipeline `pipeline_id` through with the
  drafts of request `request_id`: `%{id, name, revision}`, by name, those
  `actor` may read. None when the request is closed or a read failed (logged).
  """
  @spec main_flows(String.t(), String.t(), term(), String.t()) ::
          [%{id: String.t(), name: String.t(), revision: pos_integer()}]
  def main_flows(request_id, pipeline_id, actor, tenant_id) do
    with {:ok, entries} <- of_request(request_id, actor, tenant_id),
         drafts = drafts(entries),
         # Its own draft switched off, no call runs it.
         true <- Map.has_key?(drafts, pipeline_id) do
      pipeline_id
      |> CalledDrafts.main_flows(drafts, without(served(tenant_id, nil), entries))
      |> Enum.map(&to_string(&1.id))
      |> readable(actor, tenant_id)
    else
      _none_or_logged -> []
    end
  end

  @doc """
  The main flows a send can reach the saved pipeline `pipeline_id` through,
  as `main_flows/4` gives them: those that call it as they are live, or as
  last saved, `saved` being the tenant's pipelines so.
  """
  @spec saved_main_flows(String.t(), [map()], term(), String.t()) ::
          [%{id: String.t(), name: String.t(), revision: pos_integer()}]
  def saved_main_flows(pipeline_id, saved, actor, tenant_id) do
    [served(tenant_id, nil), Enum.filter(saved, & &1.enabled)]
    |> Enum.flat_map(&CalledDrafts.main_flows(pipeline_id, %{}, &1))
    |> Enum.map(&to_string(&1.id))
    |> Enum.uniq()
    |> readable(actor, tenant_id)
  end

  @doc """
  The revision of pipeline `pipeline_id` a send through `main_id` in
  environment `environment_id` (nil for Live) reaches through its calls:
  `:none` when it reaches none, `:unknown` when what is served could not be
  read (logged).
  """
  @spec revision_run(String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, pos_integer()} | :none | :unknown
  def revision_run(main_id, pipeline_id, environment_id, tenant_id) do
    with {:ok, served} <- read_served(tenant_id, environment_id) do
      by_id = Map.new(served, &{to_string(&1.id), &1})

      with %{^main_id => main, ^pipeline_id => pipeline} <- by_id,
           others = Enum.reject(served, &(to_string(&1.id) == pipeline_id)),
           [_found] <- CalledDrafts.reachable(main, %{pipeline_id => pipeline}, others) do
        {:ok, pipeline.revision}
      else
        _not_served_or_not_called -> :none
      end
    end
  end

  @doc """
  The other drafts of request `request_id` beside the one of `pipeline_id`,
  as last saved: pipeline id => `%{name, pipeline}`. The preview of that
  draft runs them where it calls them (`Pipelines.Preview`'s
  `:called_drafts`). One that is switched off is left out, so the preview
  runs what is saved there. None when the request is closed or a read
  failed (logged).
  """
  @spec others(String.t(), String.t(), term(), String.t()) ::
          %{String.t() => %{name: String.t(), pipeline: map()}}
  def others(request_id, pipeline_id, actor, tenant_id) do
    case of_request(request_id, actor, tenant_id) do
      {:ok, entries} ->
        names = names(entries)

        for {id, pipeline} <- drafts(entries),
            id != pipeline_id,
            into: %{},
            do: {id, %{name: Map.fetch!(names, id), pipeline: pipeline}}

      {:error, _logged} ->
        %{}
    end
  end

  defp of_request(request_id, actor, tenant_id) do
    with {:ok, entries} <-
           Drafts.for_request(%Intake{id: request_id, tenant_id: tenant_id}, actor),
         do: {:ok, Enum.filter(entries, &(&1.request.status in Flow.open()))}
  end

  # Those that run: pipeline id => the draft as a pipeline.
  defp drafts(entries) do
    for %{draft: draft, pipeline: %{id: id}} <- entries,
        attrs = RequestDraft.attrs(draft.definition),
        attrs[:enabled] != false,
        into: %{},
        do: {id, Map.merge(attrs, %{id: id, tenant_id: draft.tenant_id})}
  end

  defp reached(nil, _entries, _drafts, _served), do: []

  defp reached(caller, entries, drafts, served) do
    caller
    |> CalledDrafts.reachable(drafts, without(served, entries))
    |> named(entries)
  end

  defp named(ids, entries) do
    names = names(entries)
    Enum.map(ids, &%{id: &1, name: Map.fetch!(names, &1)})
  end

  defp names(entries), do: Map.new(entries, &{&1.pipeline.id, &1.pipeline.name})

  # A drafted pipeline is served as its draft, or not at all.
  defp without(served, entries) do
    drafted = MapSet.new(entries, & &1.pipeline.id)
    Enum.reject(served, &MapSet.member?(drafted, to_string(&1.id)))
  end

  defp served(tenant_id, environment_id) do
    case read_served(tenant_id, environment_id) do
      {:ok, pipelines} -> pipelines
      :unknown -> []
    end
  end

  defp read_served(tenant_id, environment_id) do
    case Engine.served_set(tenant_id, environment_id) do
      {:ok, pipelines} -> {:ok, pipelines}
      :default -> {:ok, CallTargets.pipelines(tenant_id)}
      # Logged by the engine.
      :error -> :unknown
    end
  end

  # One that is private as saved is no main flow, whatever a draft or Live
  # says: its Send request does not open.
  defp readable([], _actor, _tenant_id), do: []

  defp readable(ids, actor, tenant_id) do
    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name, :revision, :private])
    |> Ash.Query.sort(:name)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        for pipeline <- pipelines, not Private.private?(pipeline) do
          %{id: to_string(pipeline.id), name: pipeline.name, revision: pipeline.revision}
        end

      {:error, error} ->
        Logger.error("Requests: the main flows of #{tenant_id} were not read: #{inspect(error)}")
        []
    end
  end
end
