defmodule Alternera.Intakes.GoingLive do
  @moduledoc """
  Whether what was built for a request is live, in a tenant with release
  control (`Pipelines.Releases.control?/1`), where a saved pipeline waits for
  a release (`read/2`). It is what a request's Go live goes by
  (`Intakes.Steps`). Without release control a save is live at once, and
  there is nothing to read.

  What was built is one revision of each pipeline the request is about
  (`Intakes.Drafts.wanted/2`): the newest one saved from the first start of
  the building until the request was last marked as built. A pipeline that is
  linked to the request or given as an answer and was not saved in that time
  counts with the newest revision from before the build; one that only a flow
  names is then around the change, and is left out. A pipeline is live once the
  default environment serves that revision or a newer one, so it is no longer
  live after a roll back.

  `unconfirmed/3` is the same from a release's side: the requests it would
  bring live before the one who asked has said that it works. `waiting/2` is
  it for a list of requests: which of them are not live yet.

  Read as the system actor: everyone who opens the request reads the same.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Checks
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Revisions
  alias Alternera.SystemActor

  @typedoc """
  `state`: `:live`; `:ready`, a release that is not active yet holds what is
  not live; `:unreleased`, none does; `:unknown`, it could not be read
  (logged). `release` is that release, or for `:live` the one that first
  brought all of it live (nil when none is known). `holds` and `of` say how
  many of the pipelines that are not live the release holds. `tried_in` are
  the other environments that run all of it, in the tenant's order, each with
  its release (nil where it follows the saves).
  """
  @type t :: %{
          state: :live | :ready | :unreleased | :unknown,
          release: PipelineRelease.t() | nil,
          holds: non_neg_integer(),
          of: non_neg_integer(),
          tried_in: [%{name: String.t(), release: PipelineRelease.t() | nil}]
        }

  @unknown %{state: :unknown, release: nil, holds: 0, of: 0, tried_in: []}

  @doc """
  Where what was built for `request` stands; `links` are its resolved links
  (`Submissions.resolve_links/1`). Nil while it is not built, without release
  control, and when no pipeline was built for it.
  """
  @spec read(Intake.t(), [map()]) :: t() | nil
  def read(%Intake{status: :built, tenant_id: tenant_id} = request, links) do
    if Releases.control?(tenant_id) do
      case built(request, links) do
        built when built == %{} -> nil
        built -> stands(tenant_id, built)
      end
    end
  end

  def read(_request, _links), do: nil

  defp stands(tenant_id, built) do
    with {:ok, columns} <- EnvironmentReleases.overview(tenant_id),
         {:ok, releases} <- Releases.list(tenant_id, SystemActor.new()) do
      {[live], named} = Enum.split_with(columns, &(&1.key == :default))
      waiting = Map.reject(built, &runs?(live.items, &1))

      tried_in =
        for column <- named,
            not column.follows_default,
            Enum.all?(built, &runs?(column.items, &1)),
            do: %{name: column.name, release: column.release}

      Map.merge(
        %{of: map_size(waiting), holds: 0, release: nil, tried_in: tried_in},
        if(waiting == %{},
          do: %{state: :live, release: brought(releases, built)},
          else: ready(releases, waiting)
        )
      )
    else
      _logged -> @unknown
    end
  end

  # The release to activate: of those not active yet, the one that holds the
  # most of what waits, the newest of them.
  defp ready(releases, waiting) do
    releases
    |> Enum.filter(&is_nil(&1.activated_at))
    |> Enum.map(&{&1, Enum.count(waiting, fn one -> runs?(&1.selection, one) end)})
    |> Enum.max_by(&elem(&1, 1), fn -> {nil, 0} end)
    |> case do
      {_none, 0} -> %{state: :unreleased}
      {release, holds} -> %{state: :ready, release: release, holds: holds}
    end
  end

  @doc """
  Those of `requests` that are built and not live, by id: `:waiting`, or
  `:unknown` when what is live could not be read (logged). Empty without
  release control. Read anew, with their history, links and type.
  """
  @spec waiting(String.t(), [Intake.t()]) :: %{String.t() => :waiting | :unknown}
  def waiting(tenant_id, requests) do
    built = Enum.filter(requests, &(&1.status == :built))

    if built != [] and Releases.control?(tenant_id) do
      with {:ok, columns} <- EnvironmentReleases.overview(tenant_id),
           {:ok, built} <- with_what_was_built(built, tenant_id) do
        live = Enum.find(columns, &(&1.key == :default)).items

        for request <- built,
            request |> built(own_links(request)) |> Enum.any?(&(not runs?(live, &1))),
            into: %{},
            do: {request.id, :waiting}
      else
        _logged -> Map.new(built, &{&1.id, :unknown})
      end
    else
      %{}
    end
  end

  defp with_what_was_built(requests, tenant_id) do
    with {:error, error} <-
           Ash.load(requests, [:events, :links, :intake_type_version],
             actor: SystemActor.new(),
             tenant: tenant_id
           ) do
      Logger.error("Requests: failed to read what was built for them: #{inspect(error)}")
      {:error, error}
    end
  end

  # Its links as `Submissions.resolve_links/1` gives them, by the names kept.
  defp own_links(request),
    do: Enum.map(request.links, &%{link: &1, exists?: true, name: &1.target_name})

  # The first release all of it was live with.
  defp brought(releases, built) do
    releases
    |> Enum.filter(
      &(&1.activated_at != nil and Enum.all?(built, fn one -> runs?(&1.items, one) end))
    )
    |> Enum.min_by(& &1.activated_at, DateTime, fn -> nil end)
  end

  defp runs?(items, {id, revision}) do
    case items do
      %{^id => serves} when is_integer(serves) -> serves >= revision
      _not_there -> false
    end
  end

  # What was built: `%{pipeline id => revision}`.
  defp built(request, links) do
    said = Drafts.said(request, links)
    ids = request |> Drafts.wanted(links) |> Enum.map(&to_string(elem(&1, 0)))
    {started, built} = span(request)

    saves =
      request.tenant_id
      |> Revisions.saved_at(ids)
      |> Enum.filter(fn {_revision, at} -> built == nil or not DateTime.after?(at, built) end)
      |> Enum.group_by(fn {{id, _revision}, _at} -> id end, fn {{_id, revision}, at} ->
        {revision, at}
      end)

    for {id, saves} <- saves,
        during = Enum.filter(saves, fn {_revision, at} -> not before?(at, started) end),
        saves = if(during == [] and id in said, do: saves, else: during),
        saves != [],
        into: %{},
        do: {id, saves |> Enum.map(&elem(&1, 0)) |> Enum.max()}
  end

  defp before?(_at, nil), do: false
  defp before?(at, started), do: DateTime.before?(at, started)

  # From the first start of the building to the last time it was marked as built.
  defp span(request) do
    moves = Enum.filter(List.wrap(request.events), &(&1.kind == :status))
    at = fn status -> for %{to_status: ^status, inserted_at: at} <- moves, do: at end

    {Enum.min(at.(:in_progress), DateTime, fn -> nil end),
     Enum.max(at.(:built), DateTime, fn -> nil end)}
  end

  @doc """
  For each release, by its id, the titles of the requests whose change it
  would bring live while the one who asked has not confirmed it: built by
  someone else, about a pipeline by a link, an answer or a flow, with a
  revision that the release holds and `live` (`%{pipeline id => revision}`)
  does not. It is what a person who activates is told; nothing is refused for
  it.
  """
  @spec unconfirmed(String.t(), [PipelineRelease.t()], map()) :: %{term() => [String.t()]}
  def unconfirmed(_tenant_id, [], _live), do: %{}

  def unconfirmed(tenant_id, releases, live) do
    ids = releases |> Enum.flat_map(&Map.keys(&1.selection || %{})) |> Enum.uniq()

    waiting =
      for request <- built_with(tenant_id, ids),
          not Checks.same_person?(request, %{requester_builds: true}),
          do:
            {request.title,
             request
             |> built(own_links(request))
             |> Enum.reject(fn one -> runs?(live, one) end)}

    Map.new(releases, fn release ->
      titles =
        for {title, built} <- waiting,
            Enum.any?(built, fn one -> runs?(release.selection || %{}, one) end),
            do: title

      {release.id, Enum.sort(titles)}
    end)
  end

  # The built requests about one of the pipelines `ids` that nobody confirmed.
  defp built_with(tenant_id, ids) do
    ids = MapSet.new(ids, &to_string/1)

    Intake
    |> Ash.Query.filter(status == :built)
    |> Ash.Query.deselect([:search_text])
    |> Ash.Query.load([:links, :intake_type_version])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, requests} ->
        requests
        |> Enum.filter(&(Submissions.confirmed(&1) == nil and about?(&1, ids)))
        |> with_what_was_built(tenant_id)
        |> case do
          {:ok, requests} -> requests
          {:error, _logged} -> []
        end

      {:error, error} ->
        Logger.error("Releases: failed to read the unconfirmed requests: #{inspect(error)}")
        []
    end
  end

  defp about?(request, ids) do
    pipelines = Drafts.named(request) ++ Drafts.said(request, own_links(request))
    Enum.any?(pipelines, &(&1 in ids))
  end

  @doc "A release as a request names it: its version, else its number."
  @spec name(PipelineRelease.t()) :: String.t()
  def name(%{version: version}) when is_binary(version), do: "release #{version}"
  def name(%{number: number}), do: "release #{number}"
end
