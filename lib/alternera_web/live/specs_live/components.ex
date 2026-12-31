defmodule AlterneraWeb.SpecsLive.Components do
  @moduledoc """
  What the pages of the Specs section share: the tab bar that makes
  **Specs** (`/specs`), **Requests** (`/work`) and **Tasks**
  (`/work?list=tasks`) one section, the counts it shows, who may edit a
  spec, and how a scenario's proof (`Alternera.Specs.Proof`) is said and
  coloured.

  A proof is always said in words; the colour beside it is safe for
  red-green colour blindness (`ObservatoryLive.StatusColours`: sky for
  proven, orange for failing).
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  require Logger

  alias Alternera.Intakes.Submissions
  alias Alternera.Specs.Library
  alias Alternera.Work.Tasks
  alias AlterneraWeb.ObservatoryLive.StatusColours
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.WorkLive.Filter, as: WorkFilter

  @doc """
  Whether `user` may edit the tenant's specs: a tenant admin or a
  developer, as for pipeline tests (`TestWriteAccess`; the resources' policies
  decide in the end). `memberships` is a mount's `:mount_memberships`.
  """
  @spec can_edit?(map() | nil, String.t() | nil, list() | nil) :: boolean()
  def can_edit?(user, tenant_id, memberships \\ nil),
    do: TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id, memberships))

  @doc """
  The section's lists, for `Layouts.app`'s `:sections` slot. `active` is
  `"specs"`, `"requests"` or `"tasks"`;
  the page handles `list_tab` (`tab_path/2` gives where a tab leads).
  """
  attr :active, :string, required: true
  attr :specs, :any, default: nil, doc: "how many specs, or nil for no count"
  attr :requests, :any, default: nil, doc: "how many open requests"
  attr :tasks, :any, default: nil, doc: "how many open tasks"

  def section_tabs(assigns) do
    ~H"""
    <.side_nav
      numbered
      id="work-tabs"
      active={@active}
      on_select="list_tab"
      label="Specs, requests and tasks"
    >
      <:tab id="specs" label="Specs" group="" icon="hero-clipboard-document-check" count={@specs} />
      <:tab id="requests" label="Requests" group="" icon="hero-inbox" count={@requests} />
      <:tab id="tasks" label="Tasks" group="" icon="hero-check-circle" count={@tasks} />
    </.side_nav>
    """
  end

  @doc "Where a tab of the section leads, with the tenant query kept."
  @spec tab_path(map(), String.t()) :: String.t()
  def tab_path(tenant_query, "requests"), do: SystemsComponents.href(tenant_query, "/work")

  def tab_path(tenant_query, "tasks"),
    do: SystemsComponents.href(tenant_query, "/work", %{"list" => "tasks"})

  def tab_path(tenant_query, _specs), do: SystemsComponents.href(tenant_query, "/specs")

  @doc """
  The counts the Requests and Tasks tabs show before a filter is set (the
  user's own open requests and open tasks, as Work counts them), for the
  Specs page. A failed read is logged and shows no count.
  """
  @spec work_counts(String.t(), map(), boolean()) :: %{
          requests: integer() | nil,
          tasks: integer() | nil
        }
  def work_counts(tenant_id, user, can_build) do
    filters = WorkFilter.empty()
    ctx = %{user: user, can_build: can_build, today: Date.utc_today()}
    whose = filters |> WorkFilter.request_filters(ctx, true) |> Map.put(:status, "open")

    %{
      requests: open_requests(tenant_id, user, whose),
      tasks: open_tasks(tenant_id, user, filters)
    }
  end

  defp open_requests(tenant_id, user, whose) do
    case Submissions.count(tenant_id, user, whose) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error("Specs: failed to count the requests of #{tenant_id}: #{inspect(error)}")
        nil
    end
  end

  defp open_tasks(tenant_id, user, filters) do
    case Tasks.list(tenant_id, user, %{}) do
      {:ok, tasks} ->
        tasks |> WorkFilter.whose_tasks(filters, user) |> Enum.count(&(&1.state != :done))

      {:error, error} ->
        Logger.error("Specs: failed to read the tasks of #{tenant_id}: #{inspect(error)}")
        nil
    end
  end

  @doc "How many specs the tenant has, for the tab; nil (no count) when the read failed."
  @spec spec_count(String.t() | nil, map() | nil) :: integer() | nil
  def spec_count(nil, _user), do: nil

  def spec_count(tenant_id, user) do
    case Library.count(tenant_id, user) do
      {:ok, count} -> count
      {:error, _logged} -> nil
    end
  end

  @doc "A scenario's proof in words, as its pill says it."
  @spec proof_words(atom(), [map()]) :: String.t()
  def proof_words(:proven, tests) do
    case Enum.count(tests, & &1.enabled) do
      1 -> "Proven by 1 test"
      count -> "Proven by #{count} tests"
    end
  end

  def proof_words(:failing, _tests), do: "Failing"
  def proof_words(:cannot_run, _tests), do: "Test cannot run"
  def proof_words(:not_run, _tests), do: "Not run"
  def proof_words(:no_test, _tests), do: "No test yet"
  def proof_words(:question, _tests), do: "Has a question"

  @doc """
  A scenario's leading mark: a shape of its own for each state, so no
  reading depends on its colour.
  """
  @spec proof_icon(atom()) :: String.t()
  def proof_icon(:proven), do: "hero-check"
  def proof_icon(:failing), do: "hero-x-circle"
  def proof_icon(:cannot_run), do: "hero-exclamation-triangle"
  def proof_icon(:not_run), do: "hero-clock"
  def proof_icon(:no_test), do: "hero-minus-circle"
  def proof_icon(:question), do: "hero-question-mark-circle"

  @doc "A proof state that is not proven, in the words beside its mark."
  @spec proof_note(atom()) :: String.t()
  def proof_note(:failing), do: "Failing"
  def proof_note(:cannot_run), do: "Test cannot run"
  def proof_note(:not_run), do: "Test not run"
  def proof_note(:no_test), do: "No test yet"
  def proof_note(:question), do: "Has a question"

  @doc """
  The text colour of a proof mark: a failure is the Observatory's orange,
  never red, and a test that cannot run its fuchsia.
  """
  @spec proof_tone(atom()) :: String.t()
  def proof_tone(:proven), do: StatusColours.direction_text(:improved)
  def proof_tone(:cannot_run), do: StatusColours.error_text()
  def proof_tone(_not_proven), do: StatusColours.direction_text(:regressed)

  @doc "The pill colour of a proof state."
  @spec proof_color(atom()) :: String.t()
  def proof_color(:proven), do: "sky"
  def proof_color(:failing), do: "orange"
  def proof_color(:cannot_run), do: "fuchsia"
  def proof_color(:question), do: "amber"
  def proof_color(_not_run_or_no_test), do: "gray"

  @doc "A linked test's latest outcome in words and its pill colour."
  @spec outcome(map()) :: {String.t(), String.t()}
  def outcome(%{enabled: false}), do: {"Disabled", "gray"}
  def outcome(%{outcome: :passed}), do: {"Passed", "sky"}
  def outcome(%{outcome: :failed}), do: {"Failed", "orange"}
  def outcome(%{outcome: :error}), do: {"Cannot run", "fuchsia"}
  def outcome(%{outcome: nil}), do: {"Not run", "gray"}
  def outcome(%{outcome: other}), do: {Phoenix.Naming.humanize(other), "fuchsia"}

  @doc "Under the outcome of a test that could not run: why, and the way to it."
  attr :test, :map, required: true
  attr :href, :string, required: true

  def cannot_run(assigns) do
    ~H"""
    <p
      :if={@test.enabled and @test.outcome == :error}
      class="alternera-page-note mt-1"
      data-could-not-run
    >
      {@test[:why] || "The test itself could not run."}
      <.link class="text-blue-600 dark:text-blue-400 hover:underline" navigate={@href}>
        Open the test
      </.link>
    </p>
    """
  end

  @doc "How many scenarios `counts` holds in all, and how many are not proven."
  @spec totals(map()) :: %{total: integer(), proven: integer(), not_proven: integer()}
  def totals(counts) do
    total = counts |> Map.values() |> Enum.sum()
    %{total: total, proven: counts.proven, not_proven: total - counts.proven}
  end

  @doc "What stands behind \"not proven\": each state that has scenarios, in words."
  @spec not_proven_detail(map()) :: String.t()
  def not_proven_detail(counts) do
    [
      failing: "failing",
      cannot_run: "with a test that cannot run",
      not_run: "not run",
      no_test: "without a test",
      question: "with a question"
    ]
    |> Enum.filter(fn {state, _words} -> Map.get(counts, state, 0) > 0 end)
    |> Enum.map_join(", ", fn {state, words} -> "#{counts[state]} #{words}" end)
  end

  @doc "`1 scenario`, `2 scenarios`."
  @spec plural(integer(), String.t()) :: String.t()
  def plural(1, word), do: "1 #{word}"
  def plural(count, word), do: "#{count} #{word}s"

  @doc "The proof counts of a spec as pills: proven, and not proven when there are any."
  attr :counts, :map, required: true
  attr :id, :string, default: nil

  def proof_counts(assigns) do
    assigns = assign(assigns, :totals, totals(assigns.counts))

    ~H"""
    <span id={@id} class="inline-flex flex-wrap items-center gap-1.5">
      <.alternera_badge :if={@totals.proven > 0} color="sky">
        {@totals.proven} proven
      </.alternera_badge>
      <.alternera_badge
        :if={@totals.not_proven > 0}
        color="orange"
        title={not_proven_detail(@counts)}
      >
        {@totals.not_proven} not proven
      </.alternera_badge>
    </span>
    """
  end

  @doc """
  A refusal as the Specs pages say it: the Library's sentence.
  """
  @spec page_message(term()) :: String.t()
  def page_message(error) do
    Library.error_message(error)
  end
end
