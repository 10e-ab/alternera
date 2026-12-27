defmodule Alternera.TenantFeatures do
  @moduledoc """
  The features a tenant admin turns on and off for their tenant, on the
  tenant's Features page.

  Two levels decide whether a feature is on. The installation decides what
  there is (`unavailable/1`: a licence, or a flag in `Alternera.Features`),
  and the tenant picks among that. Every feature is on until its tenant
  turns it off, but the simulator, which is off until its tenant turns it on
  (`off_by_default/0`).

  The tenant's choice is the attribute `Tenant.features_off`, the ids turned
  off. A new tenant's are `off_by_default/0`. `put/4` alone writes it, and the
  request path reads it from `Alternera.SettingsCache` (`off?/2`).
  The assistant is the exception: its switch is the one it already had
  (`Assistant.TenantConfig`), which the Features page and the Assistant
  settings page both write, so `off?/2` never answers for it.

  Off is off everywhere, and nothing is deleted:

    * pages: `AlterneraWeb.FeatureGate` sends a page of a feature that is
      off to one that says so; the header leaves its link out;
    * the HTTP API and the MCP tools: `AlterneraWeb.FeatureFlagRoutes` and
      `AlterneraWeb.Plugs.McpNormalizeInput`, which both ask
      `AlterneraWeb.FeatureSurfaces` what belongs to which feature, as the
      Workbench does;
    * traffic: with `:pipelines` off, `Pipelines.Engine.apply_pipelines/3`
      runs none (and refuses what an access check guards); with `:tests`
      off, `Testing.ProxyHook` finds none;
    * Replay: with `:simulator` off, it neither prepares a request with a
      pipeline (`Pipelines.PreparedRequest` refuses) nor saves one, and the
      Tests page lists no saved requests;
    * the downloads of a browser: `AlterneraWeb.Plugs.FeatureDownloads`;
    * the background: triggers, scheduled pipeline tests, probes and
      scenarios, the read of environments' git branches, the alert watcher
      and mails ask `off?/2` themselves.

  It is one switch over the feature, never a change to the pipelines or
  tests: a live release runs its own saved revisions, each with its own
  `enabled`, and turning the feature on again restores exactly what ran.
  """

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Features
  alias Alternera.Licensing
  alias Alternera.Resources
  alias Alternera.SettingsCache

  @topic "tenant_features"

  @type id ::
          :pipelines
          | :tests
          | :migrations
          | :resources
          | :simulator
          | :systems
          | :specs
          | :requests
          | :alerts
          | :assistant
          | :observatory

  @type feature :: %{
          id: id(),
          name: String.t(),
          group: String.t(),
          description: String.t()
        }

  @features [
    %{
      id: :pipelines,
      name: "Pipelines",
      group: "Build",
      description: "Change, answer and route traffic with steps. Includes APIs and schedules."
    },
    %{
      id: :tests,
      name: "Tests",
      group: "Build",
      description: "Mocks and checks on traffic, and scheduled pipeline tests."
    },
    %{
      id: :migrations,
      name: "Migrations",
      group: "Build",
      description: "Move integrations here from another platform, compared on recorded traffic."
    },
    %{
      id: :resources,
      name: "Resources",
      group: "Build",
      description: "Records that pipelines look up, such as currencies and units."
    },
    %{
      id: :simulator,
      name: "Simulator",
      group: "Build",
      description: "Prepare a recorded request with a pipeline, and save it to send again."
    },
    %{
      id: :systems,
      name: "Systems",
      group: "Know and plan",
      description: "The systems your traffic goes to, and the people who know them."
    },
    %{
      id: :specs,
      name: "Specs",
      group: "Know and plan",
      description: "What everything is meant to do, with scenarios and links to tests."
    },
    %{
      id: :requests,
      name: "Requests",
      group: "Know and plan",
      description: "What people ask for, the tasks that come of it, and guest pages."
    },
    %{
      id: :alerts,
      name: "Alerts",
      group: "Run",
      description: "Watches traffic and tells people when something is wrong."
    },
    %{
      id: :assistant,
      name: "Assistant",
      group: "Run",
      description: "An AI assistant beside every page."
    },
    %{
      id: :observatory,
      name: "Observatory",
      group: "Run",
      description: "Load, system and conformance test runs of this installation."
    }
  ]

  @ids Enum.map(@features, & &1.id)
  # The assistant's switch is `Assistant.TenantConfig`'s.
  @stored Enum.map(@ids -- [:assistant], &Atom.to_string/1)

  @off_by_default ["simulator"]

  @doc """
  The ids a tenant has off until it turns them on, as stored: the default of
  `Tenant.features_off`.
  """
  @spec off_by_default() :: [String.t()]
  def off_by_default, do: @off_by_default

  @doc "Every feature, in the page's order."
  @spec all() :: [feature()]
  def all, do: @features

  @doc "The ids `Tenant.features_off` may hold, as stored."
  @spec stored_ids() :: [String.t()]
  def stored_ids, do: @stored

  @doc "The feature with `id` (an atom or its string), or nil."
  @spec get(id() | String.t()) :: feature() | nil
  def get(id), do: Enum.find(@features, &(to_string(&1.id) == to_string(id)))

  @doc """
  Why the installation does not have feature `id`: `:unlicensed`,
  `:installation` (off by its flag) or `:restart_needed` (licensed after
  boot); nil when it has it.
  """
  @spec unavailable(id()) :: :unlicensed | :installation | :restart_needed | nil
  def unavailable(:assistant),
    do: if(Licensing.feature_enabled?(:assistant), do: nil, else: :unlicensed)

  def unavailable(:observatory),
    do: if(Features.observatory_enabled?(), do: nil, else: :installation)

  def unavailable(:resources) do
    case Resources.availability() do
      :ok -> nil
      {:error, reason} -> reason
    end
  end

  def unavailable(_id), do: nil

  @doc """
  Whether `tenant_id` turned feature `id` off. Read from the settings
  cache, so it may be asked per request; no tenant has `off_by_default/0` off.
  """
  @spec off?(String.t() | nil, id()) :: boolean()
  def off?(tenant_id, id), do: Atom.to_string(id) in off(tenant_id)

  @doc "Whether `tenant_id` uses feature `id`: the installation has it and the tenant did not turn it off."
  @spec on?(String.t() | nil, id()) :: boolean()
  def on?(tenant_id, id), do: unavailable(id) == nil and not off?(tenant_id, id)

  @doc "The ids `tenant_id` turned off, as stored."
  @spec off(String.t() | nil) :: [String.t()]
  def off(tenant_id),
    do: SettingsCache.get_setting(tenant_id, :features_off, @off_by_default) || @off_by_default

  @doc """
  Turns feature `id` of `tenant` on or off as `actor`, and announces it
  (`subscribe/0`) when it changed. The assistant is refused: its switch is
  `Assistant.TenantConfig`'s.
  """
  @spec put(Tenant.t(), id(), boolean(), term()) :: {:ok, Tenant.t()} | {:error, term()}
  def put(_tenant, :assistant, _on?, _actor), do: {:error, :assistant_settings}

  def put(%Tenant{} = tenant, id, on?, actor) when id in @ids do
    # The list comes from the row, under a lock, not from the page's copy
    # (`Changes.SwitchFeature`): another admin may have switched another
    # feature since it was read. The rest of the row, which the settings
    # cache takes whole, is read again here.
    with {:ok, tenant} <- Ash.get(Tenant, tenant.id, actor: actor),
         {:ok, tenant} <-
           Ash.update(tenant, %{feature: Atom.to_string(id), on?: on?},
             action: :switch_feature,
             actor: actor
           ) do
      broadcast(tenant.id, id, on?)
      {:ok, tenant}
    else
      {:error, error} ->
        Logger.error(
          "Feature #{id} of tenant #{tenant.id} could not be turned " <>
            "#{if on?, do: "on", else: "off"}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Tells the open pages, on every node, that `id` was switched: `put/4` does,
  and `Assistant.TenantConfig.put/3` for the assistant's own switch.
  """
  @spec broadcast(String.t(), id(), boolean()) :: :ok | {:error, term()}
  def broadcast(tenant_id, id, on?),
    do:
      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        @topic,
        {:tenant_features_changed, tenant_id, id, on?}
      )

  @doc """
  Subscribes the caller to `{:tenant_features_changed, tenant_id, id, on?}`,
  sent on every node after a switch.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)

  # The features of a page or a download by its path's first segment. A
  # document is a request's or a system's, so its page needs only one of the
  # two.
  @pages %{
    "pipelines" => [:pipelines],
    "tests" => [:tests],
    "migrations" => [:migrations],
    "resources" => [:resources],
    "systems" => [:systems],
    "people" => [:systems],
    "quantum-readiness" => [:systems],
    "specs" => [:specs],
    "work" => [:requests],
    "requests" => [:requests],
    "documents" => [:requests, :systems],
    "alerts" => [:alerts],
    "observatory" => [:observatory]
  }

  @doc """
  The feature `tenant_id` turned off that closes the page at `path`, or nil
  for a page it may open. The path is decoded as the router decodes it, so
  `/sp%65cs` is `/specs`.
  """
  @spec page_off(String.t() | nil, String.t()) :: id() | nil
  def page_off(tenant_id, path) when is_binary(path) do
    with segment when is_binary(segment) <-
           path |> String.split("/", trim: true) |> Enum.map(&URI.decode/1) |> segment(),
         [first | _] = features <- Map.get(@pages, segment),
         true <- Enum.all?(features, &off?(tenant_id, &1)) do
      first
    else
      _open -> migration_page_off(tenant_id, path)
    end
  end

  # A migration moves requests to a pipeline, so its pages need both features.
  defp migration_page_off(tenant_id, path) do
    if path |> String.split("/", trim: true) |> Enum.map(&URI.decode/1) |> segment() ==
         "migrations" and off?(tenant_id, :pipelines),
       do: :pipelines
  end

  # `/export/pipelines` and `/export/tests/:id` are of what they export; the
  # export page itself is of no feature.
  defp segment(["export", kind | _rest]), do: kind
  defp segment([segment | _rest]), do: segment
  defp segment([]), do: nil

  @doc "The path of feature `id`'s first page."
  @spec home_path(id()) :: String.t()
  def home_path(:requests), do: "/work"
  def home_path(:assistant), do: "/"
  def home_path(:simulator), do: "/tests"
  def home_path(id), do: "/#{id}"
end
