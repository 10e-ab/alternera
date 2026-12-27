defmodule AlterneraWeb.FeatureUse do
  @moduledoc """
  What a tenant has active of a feature (`Alternera.TenantFeatures`), and
  what stops when it is turned off: the prompt of the tenant's Features
  page. `read/2` answers nil when nothing is active, and the feature is then
  turned off without one. `blocked?` says it cannot be turned off until the
  effects named are dealt with.
  """

  require Logger

  alias Alternera.Alerts.Settings, as: AlertSettings
  alias Alternera.Intakes.Flow
  alias Alternera.Pipelines.{Engine, EnvironmentReleases, EnvironmentSettings}
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures

  @type use_of :: %{
          count: pos_integer(),
          title: String.t(),
          effects: [String.t()],
          blocked?: boolean(),
          link: %{label: String.t(), path: String.t()}
        }

  @doc """
  What of feature `id` is active in the tenant, nil when nothing is, or
  `{:error, term()}` (logged) when that could not be read.
  """
  @spec read(String.t(), TenantFeatures.id()) :: {:ok, use_of() | nil} | {:error, term()}
  def read(tenant_id, :pipelines) do
    with {:ok, running} <- running_pipelines(tenant_id),
         {:ok, [triggers, no_server]} <-
           counts(tenant_id, """
           SELECT (SELECT count(*) FROM pipeline_triggers WHERE tenant_id = $1 AND enabled),
                  (SELECT count(*) FROM reverse_sites
                   WHERE tenant_id = $1 AND enabled AND upstream_host IS NULL)
           """) do
      count = MapSet.size(running)

      used(count + triggers, fn ->
        %{
          count: count,
          title:
            if(count > 0,
              do: "#{counted(count, "active pipeline")} will stop working",
              else: "#{counted(triggers, "schedule or queue", "schedules and queues")} will stop"
            ),
          effects:
            [
              "Requests go straight to their server, unchanged.",
              "Requests to a pipeline or an API that checks access are refused (503). " <>
                "A check made by a step inside a pipeline, such as a script, is not made.",
              no_server > 0 &&
                "#{counted(no_server, "site")} with no server behind " <>
                  "#{if no_server == 1, do: "it", else: "them"} will answer 404, unless a test answers.",
              triggers > 0 &&
                "#{counted(triggers, "schedule or queue", "schedules and queues")} will stop. " <>
                  "Messages wait in their queues."
            ]
            |> Enum.filter(& &1),
          link: %{label: "Show the pipelines", path: "/pipelines"}
        }
      end)
    end
  end

  def read(tenant_id, :releases) do
    with {:ok, %{control?: control?, environments: environments}} <-
           TenantFeatures.releases_in_use(tenant_id) do
      {:ok,
       %{
         count: length(environments),
         blocked?: true,
         title: "Releases decide what runs now",
         effects:
           [
             control? && "Release control is on. Turn it off on the Releases tab first.",
             environments != [] &&
               "#{Enum.join(environments, ", ")} " <>
                 "#{if length(environments) == 1, do: "runs", else: "run"} a release. " <>
                 "Set what it runs to What is saved, under Environments, first."
           ]
           |> Enum.filter(& &1),
         link: %{label: "Show the releases", path: TenantFeatures.home_path(:releases)}
       }}
    end
  end

  def read(tenant_id, :tests) do
    with {:ok, [mocks, others, schedules]} <-
           counts(tenant_id, """
           SELECT (SELECT count(*) FROM tests WHERE tenant_id = $1 AND enabled AND type = 'mock'),
                  (SELECT count(*) FROM tests WHERE tenant_id = $1 AND enabled AND type <> 'mock'),
                  (SELECT count(*) FROM pipeline_test_schedules WHERE tenant_id = $1 AND enabled)
           """) do
      count = mocks + others

      used(count + schedules, fn ->
        %{
          count: count,
          title:
            if(count > 0,
              do: "#{counted(count, "active test")} will stop working",
              else: "#{counted(schedules, "scheduled test run")} will stop"
            ),
          effects:
            [
              mocks > 0 &&
                "#{counted(mocks, "mock")} will stop answering: those requests go to the real server.",
              others > 0 && "#{counted(others, "check")} on traffic will stop.",
              schedules > 0 && "#{counted(schedules, "scheduled test run")} will stop."
            ]
            |> Enum.filter(& &1),
          link: %{label: "Show the tests", path: "/tests"}
        }
      end)
    end
  end

  def read(tenant_id, :systems) do
    with {:ok, [systems, people]} <-
           counts(tenant_id, """
           SELECT (SELECT count(*) FROM external_systems WHERE tenant_id = $1),
                  (SELECT count(*) FROM people WHERE tenant_id = $1)
           """) do
      used(systems + people, fn ->
        %{
          count: systems,
          title:
            "#{counted(systems, "system")} and #{counted(people, "person", "people")} will be hidden",
          effects: [
            "The Systems and People pages go away.",
            "Mail sent to a system's address is not taken in."
          ],
          link: %{label: "Show the systems", path: "/systems"}
        }
      end)
    end
  end

  def read(tenant_id, :simulator) do
    with {:ok, [saved, simulations, running]} <-
           counts(tenant_id, """
           SELECT (SELECT count(*) FROM saved_requests WHERE tenant_id = $1),
                  (SELECT count(*) FROM simulations WHERE tenant_id = $1),
                  (SELECT count(*) FROM simulation_runs WHERE tenant_id = $1 AND status = 'running')
           """) do
      used(saved + simulations, fn ->
        %{
          count: saved,
          title:
            "#{counted(saved, "saved request")} and #{counted(simulations, "simulation")} will be hidden",
          effects:
            Enum.filter(
              [
                running > 0 && "#{counted(running, "simulation run")} will stop.",
                "Replay sends requests as recorded, and prepares none with a pipeline."
              ],
              & &1
            ),
          link: %{label: "Show the saved requests", path: "/tests?tests_tab=saved_requests"}
        }
      end)
    end
  end

  def read(tenant_id, :specs) do
    with {:ok, [specs]} <-
           counts(tenant_id, "SELECT count(*) FROM specs WHERE tenant_id = $1") do
      used(specs, fn ->
        %{
          count: specs,
          title: "#{counted(specs, "spec")} will be hidden",
          effects: ["The tests linked to their scenarios keep running."],
          link: %{label: "Show the specs", path: "/specs"}
        }
      end)
    end
  end

  def read(tenant_id, :requests) do
    with {:ok, [open, guests]} <-
           counts(
             tenant_id,
             """
             SELECT (SELECT count(*) FROM intakes WHERE tenant_id = $1 AND status = ANY($2)),
                    (SELECT count(*) FROM guest_logins WHERE tenant_id = $1)
             """,
             [Enum.map(Flow.open(), &Atom.to_string/1)]
           ) do
      used(open + guests, fn ->
        %{
          count: open,
          title:
            if(open > 0,
              do: "#{counted(open, "open request")} will be paused",
              else: "#{counted(guests, "guest")} will lose their pages"
            ),
          effects:
            [
              "Nobody can say yes, answer or write. A release that waits for a yes keeps waiting.",
              "Reminders and coming changes wait too.",
              guests > 0 && "#{counted(guests, "guest")} will not reach their pages."
            ]
            |> Enum.filter(& &1),
          link: %{label: "Show the requests", path: "/work"}
        }
      end)
    end
  end

  def read(tenant_id, :alerts) do
    actor = SystemActor.new()

    with {:ok, rules} <- AlertSettings.rules(tenant_id, actor),
         {:ok, own} <- AlertSettings.own_rules(tenant_id, actor),
         {:ok, [open]} <-
           counts(
             tenant_id,
             "SELECT count(*) FROM alerts WHERE tenant_id = $1 AND state = 'open'"
           ) do
      count = Enum.count(rules ++ own, & &1.enabled)

      used(count + open, fn ->
        %{
          count: count,
          title: "#{counted(count, "alert rule")} will stop watching",
          effects:
            [
              "Nobody is told when something goes wrong.",
              "Raise an alert steps in pipelines do nothing.",
              open > 0 && "#{counted(open, "open alert")} will stay open, unseen."
            ]
            |> Enum.filter(& &1),
          link: %{label: "Show the rules", path: "/alerts/rules"}
        }
      end)
    end
  end

  # What a migration keeps from clients stays kept (`MigrationUnit.held/3`).
  def read(tenant_id, :migrations) do
    with {:ok, [migrations, held]} <-
           counts(tenant_id, """
           SELECT (SELECT count(*) FROM migration_units WHERE tenant_id = $1),
                  (SELECT count(*) FROM migration_units u
                   WHERE tenant_id = $1 AND pipeline_id IS NOT NULL
                     AND NOT EXISTS (SELECT 1 FROM migration_sites s
                                     WHERE s.unit_id = u.id AND s.answers = 'new'))
           """) do
      used(migrations, fn ->
        %{
          count: migrations,
          title: "#{counted(migrations, "migration")} will be hidden",
          effects:
            [
              "Whoever answers now goes on answering, and the requests are recorded as before.",
              held > 0 &&
                "#{counted(held, "new pipeline")} in a migration still cannot be reached by clients."
            ]
            |> Enum.filter(& &1),
          link: %{label: "Show the migrations", path: "/migrations"}
        }
      end)
    end
  end

  # Nothing of these runs for the tenant: pipelines go on reading the
  # resources, and the Observatory's runs are the installation's.
  def read(_tenant_id, id) when id in [:resources, :assistant, :observatory], do: {:ok, nil}

  # Enabled as saved, or in what an environment serves: a release runs its
  # own revisions, each with its own `enabled`.
  defp running_pipelines(tenant_id) do
    with {:ok, saved} <-
           ids(tenant_id, "SELECT id FROM pipelines WHERE tenant_id = $1 AND enabled"),
         {:ok, live} <- live(tenant_id),
         {:ok, environments} <-
           ids(
             tenant_id,
             "SELECT DISTINCT environment_id FROM pipeline_release_activations WHERE tenant_id = $1"
           ) do
      environments
      |> Enum.filter(&(EnvironmentSettings.source(&1) == :releases))
      |> Enum.reduce_while({:ok, MapSet.new(saved ++ live)}, fn environment_id, {:ok, all} ->
        case released(tenant_id, environment_id) do
          {:ok, ids} -> {:cont, {:ok, MapSet.union(all, MapSet.new(ids))}}
          # Logged by the read.
          :error -> {:halt, {:error, :release_not_read}}
        end
      end)
    end
  end

  defp live(tenant_id) do
    case Engine.read_tenant_pipelines(tenant_id) do
      {:ok, pipelines} -> {:ok, Enum.map(pipelines, & &1.id)}
      :unread -> {:error, :pipelines_not_read}
    end
  end

  defp released(tenant_id, environment_id) do
    with {:ok, %{} = active} <- EnvironmentReleases.active(tenant_id, environment_id),
         {:ok, pipelines} <- EnvironmentReleases.pipelines(tenant_id, active) do
      {:ok, Enum.map(pipelines, & &1.id)}
    else
      {:ok, nil} -> {:ok, []}
      :error -> :error
    end
  end

  defp ids(tenant_id, sql) do
    with {:ok, rows} <- query(tenant_id, sql, []),
         do: {:ok, Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)}
  end

  defp counts(tenant_id, sql, params \\ []) do
    with {:ok, [row]} <- query(tenant_id, sql, params), do: {:ok, row}
  end

  defp query(tenant_id, sql, params) do
    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id) | params]) do
      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Features: reading what tenant #{tenant_id} has active failed: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp used(0, _build), do: {:ok, nil}
  defp used(_active, build), do: {:ok, Map.put(build.(), :blocked?, false)}

  defp counted(count, one, many \\ nil)
  defp counted(1, one, _many), do: "1 #{one}"
  defp counted(count, one, many), do: "#{count} #{many || one <> "s"}"
end
