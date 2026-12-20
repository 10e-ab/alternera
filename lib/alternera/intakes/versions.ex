defmodule Alternera.Intakes.Versions do
  @moduledoc """
  A request that keeps changing: its draft change, its versions and its
  coming changes, shared by the request page, the MCP tools, accepted
  suggestions, the import and `Workers.ComingChangesWorker`.

  ## The draft change

  Before the first submit the whole request is a draft and is written
  directly (`Submissions.save/4`). After it, `put/4` gathers changes in the
  request's one draft change (`IntakeDraftChange`): kept between sittings
  until `save/3` makes it a version or `discard/2` throws it away. Whoever
  may change the request (its requester, its builder, a tenant admin)
  joins it by changing an answer, and is named on that answer. A value put
  back to the saved one leaves the draft (`undo/3` does that for one key);
  a draft with nothing left in it is gone.

  Everything that reads the request (the deciders, the assistant,
  releases, guests) reads `Intake.answers`, the saved version. Only the
  editors see the draft, through `view/2`.

  ## Versions and coming changes

  `save/3` (the draft) and `save_changes/4` (an accepted suggestion, an
  MCP call) make the next version at once, through the request's
  `:apply_version` action, which records it (`Changes.RecordVersion`). With
  a `starts_on` day after today they make a coming change instead: no
  number, nothing changes yet, and `apply_due/1` makes it the next version
  on its day. A coming change made from a draft takes the draft's values;
  on its day it changes only what it named, over the request as it is then.

  After a version is saved:

    * when it changes what the type marks "changes the decision"
      (`IntakeTypeVersion.decision_keys`, the systems and the data that
      moves by default), the deciders are asked for a fresh yes
      (`Intakes.Mail.yes_asked_again/1`); their earlier yes no longer
      counts (`Intakes.Owners`), and a release built against it waits for
      it (`Intakes.ReleaseGate`);
    * when something was built from the request, its builder gets a task
      to bring it up to the new version (one open task per request, moved
      to the newest version).

  A coming change gives the builder a task `@ahead_days` days before its
  day (at once when that is already past).

  Every call runs as `actor`: a write is refused unless the actor may
  change the request (`Intake`'s `:apply_version` policy), and an assistant
  conversation's key never writes or reads a draft: the assistant suggests
  changes on messages instead.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeDraftChange
  alias Alternera.Intakes.IntakeTypeVersion
  alias Alternera.Intakes.IntakeVersion
  alias Alternera.Intakes.Mail
  alias Alternera.SystemActor

  @parts %{
    "_title" => :title,
    "_description" => :description,
    "_systems" => :systems,
    "_flows" => :flows,
    "_data_rows" => :data_rows
  }

  @part_labels %{
    "_title" => "Title",
    "_description" => "What it is for",
    "_systems" => "Systems",
    "_flows" => "What happens",
    "_data_rows" => "Data that moves"
  }

  @ahead_days 14

  # Days a draft change waits untouched before it waits on its starter.
  @stale_draft_days 14

  @doc "The keys of a request's parts that are not answers, each to its attribute."
  def parts, do: @parts

  @doc "How many days before its day a coming change gives the builder a task."
  def ahead_days, do: @ahead_days

  @doc "Days a draft change waits untouched before it waits on whoever started it."
  def stale_draft_days, do: @stale_draft_days

  @doc """
  The ids of the requests whose draft change `user_id` started and nobody
  touched for `stale_draft_days/0` days, read as `actor`: they wait on
  their starter (Work's "Waiting for you", People's "Waiting on them").
  """
  @spec stale_drafts(String.t(), term(), String.t()) :: MapSet.t()
  def stale_drafts(tenant_id, actor, user_id) do
    before = DateTime.add(DateTime.utc_now(), -@stale_draft_days, :day)

    IntakeDraftChange
    |> Ash.Query.filter(started_by_id == ^user_id and updated_at < ^before)
    |> Ash.Query.select([:intake_id])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, drafts} ->
        MapSet.new(drafts, & &1.intake_id)

      {:error, error} ->
        Logger.error(
          "Requests: failed to read the draft changes of #{user_id}: #{inspect(error)}"
        )

        MapSet.new()
    end
  end

  @doc "A key's name on screen: a part's, or the field's label."
  @spec label(String.t(), [map()]) :: String.t()
  def label(key, fields) do
    case Map.fetch(@part_labels, key) do
      {:ok, label} -> label
      :error -> Enum.find_value(fields, key, &(&1["key"] == key && &1["label"]))
    end
  end

  @doc "The value of `key` on a request (a part or an answer)."
  @spec value(map(), String.t()) :: term()
  def value(intake, key) do
    case Map.fetch(@parts, key) do
      {:ok, attribute} -> Map.get(intake, attribute)
      :error -> Map.get(intake.answers || %{}, key)
    end
  end

  # ---- The draft change ---------------------------------------------------

  @doc "The request's draft change, or nil; `{:ok, nil}` for a reader who may not change it."
  @spec draft(Intake.t(), term()) :: {:ok, IntakeDraftChange.t() | nil} | {:error, term()}
  def draft(%Intake{} = intake, actor) do
    if assistant?(actor) do
      {:ok, nil}
    else
      IntakeDraftChange
      |> Ash.Query.filter(intake_id == ^intake.id)
      |> Ash.read_one(actor: actor, tenant: intake.tenant_id)
    end
  end

  @doc """
  The request as an editor sees it with its draft change over the saved
  version: every drafted key set to its draft value.
  """
  @spec view(Intake.t(), IntakeDraftChange.t() | nil) :: Intake.t()
  def view(intake, nil), do: intake

  def view(intake, %IntakeDraftChange{values: values}) do
    Enum.reduce(values, intake, fn {key, value}, acc ->
      case Map.fetch(@parts, key) do
        {:ok, attribute} -> Map.put(acc, attribute, value)
        :error -> %{acc | answers: Map.put(acc.answers || %{}, key, value)}
      end
    end)
  end

  @doc """
  Puts `values` (key => new value) into the request's draft change as
  `actor`, starting it when there is none. A value equal to the saved one
  leaves the draft; a draft left empty is gone. `{:ok, draft | nil}`.
  """
  @spec put(Intake.t(), term(), map()) :: {:ok, IntakeDraftChange.t() | nil} | {:error, term()}
  def put(%Intake{} = intake, actor, values) when is_map(values) do
    with :ok <- may_change(intake, actor),
         :ok <- versioned(intake),
         {:ok, draft} <- draft(intake, actor) do
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      mark = %{"by" => name(actor), "by_id" => user_id(actor), "at" => now}
      {old_values, old_marks} = if draft, do: {draft.values, draft.marks}, else: {%{}, %{}}

      {new_values, new_marks} =
        Enum.reduce(values, {old_values, old_marks}, fn {key, value}, {vals, marks} ->
          key = to_string(key)

          if same?(value(intake, key), value),
            do: {Map.delete(vals, key), Map.delete(marks, key)},
            else: {Map.put(vals, key, value), Map.put(marks, key, mark)}
        end)

      write_draft(intake, draft, new_values, new_marks, actor)
    end
  end

  @doc "Takes `key` back out of the draft change (Undo on one answer)."
  @spec undo(Intake.t(), term(), String.t()) ::
          {:ok, IntakeDraftChange.t() | nil} | {:error, term()}
  def undo(%Intake{} = intake, actor, key) do
    with :ok <- may_change(intake, actor),
         {:ok, draft} <- draft(intake, actor) do
      case draft do
        nil ->
          {:ok, nil}

        draft ->
          write_draft(
            intake,
            draft,
            Map.delete(draft.values, key),
            Map.delete(draft.marks, key),
            actor
          )
      end
    end
  end

  @doc "Throws the draft change away."
  @spec discard(Intake.t(), term()) :: :ok | {:error, term()}
  def discard(%Intake{} = intake, actor) do
    with :ok <- may_change(intake, actor),
         {:ok, draft} <- draft(intake, actor) do
      drop_draft(intake, draft)
    end
  end

  defp write_draft(_intake, nil, values, _marks, _actor) when map_size(values) == 0,
    do: {:ok, nil}

  defp write_draft(intake, draft, values, _marks, _actor) when map_size(values) == 0 do
    with :ok <- drop_draft(intake, draft), do: {:ok, nil}
  end

  defp write_draft(intake, nil, values, marks, actor) do
    IntakeDraftChange
    |> Ash.create(
      %{intake_id: intake.id, values: values, marks: marks, started_by_id: user_id(actor)},
      actor: SystemActor.new(),
      tenant: intake.tenant_id
    )
    |> case do
      {:ok, draft} ->
        {:ok, draft}

      {:error, error} ->
        # Another editor may have started the draft a moment before (one
        # draft per request): join theirs instead of failing.
        case draft(intake, actor) do
          {:ok, %IntakeDraftChange{} = draft} ->
            Logger.info(
              "Requests: joined the draft change of #{intake.id} started meanwhile: #{inspect(error)}"
            )

            write_draft(
              intake,
              draft,
              Map.merge(draft.values, values),
              Map.merge(draft.marks, marks),
              actor
            )

          _ ->
            Logger.error(
              "Requests: failed to start the draft change of #{intake.id}: #{inspect(error)}"
            )

            {:error, error}
        end
    end
  end

  defp write_draft(intake, draft, values, marks, _actor) do
    Ash.update(draft, %{values: values, marks: marks},
      actor: SystemActor.new(),
      tenant: intake.tenant_id
    )
  end

  defp drop_draft(_intake, nil), do: :ok

  defp drop_draft(intake, draft) do
    case Ash.destroy(draft, actor: SystemActor.new(), tenant: intake.tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Requests: failed to drop the draft change of #{intake.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # ---- Saving --------------------------------------------------------------

  @doc """
  Saves the request's draft change. `opts`: `:why` (required), `:starts_on`
  (a `Date`; a day after today makes it a coming change), `:source`.
  `{:ok, %{intake:, version:}}` for a version, `{:ok, %{intake:, coming:}}`
  for a coming change.
  """
  @spec save(Intake.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def save(%Intake{} = intake, actor, opts) do
    with {:ok, draft} <- draft(intake, actor),
         {:ok, draft} <- present(draft),
         {:ok, result} <- save_values(intake, actor, draft.values, draft.marks, opts) do
      # The change is saved: a draft that would not go (drop_draft logs
      # it) must not make the caller save it again.
      _ = drop_draft(intake, draft)
      {:ok, result}
    end
  end

  @doc """
  Saves `values` (key => new value) as a version at once, without the
  draft change: an accepted suggestion (`source: %{"kind" => "message",
  "message_id" => id}`), an MCP call. Same `opts` as `save/3`.
  """
  @spec save_changes(Intake.t(), term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def save_changes(%Intake{} = intake, actor, values, opts) do
    mark = %{"by" => name(actor), "by_id" => user_id(actor)}
    marks = Map.new(values, fn {key, _} -> {to_string(key), mark} end)
    values = Map.new(values, fn {key, value} -> {to_string(key), value} end)
    save_values(intake, actor, values, marks, opts)
  end

  defp present(nil), do: {:error, "there is no draft change to save"}
  defp present(draft), do: {:ok, draft}

  defp save_values(intake, actor, values, marks, opts) do
    why = opts |> Keyword.get(:why) |> trim()
    starts_on = Keyword.get(opts, :starts_on)
    today = Keyword.get(opts, :today, Date.utc_today())

    cond do
      why in [nil, ""] ->
        {:error, "say why it changed"}

      changed(intake, values) == %{} ->
        {:error, "nothing in it differs from the saved version"}

      match?(%Date{}, starts_on) and Date.after?(starts_on, today) ->
        coming(intake, actor, values, marks, why, starts_on, opts[:source], today)

      true ->
        apply_values(intake, actor, values, marks,
          why: why,
          source: opts[:source] || %{"kind" => "person"}
        )
    end
  end

  defp changed(intake, values),
    do:
      for(
        {key, value} <- values,
        not same?(value(intake, key), value),
        into: %{},
        do: {key, value}
      )

  # Makes `values` the request's next version through `:apply_version`.
  defp apply_values(intake, actor, values, marks, opts) do
    attrs = intake |> attributes(values) |> sourced(intake, values, opts[:source])

    params =
      Map.merge(attrs, %{
        why: opts[:why],
        source: opts[:source],
        marks: marks,
        coming_id: opts[:coming_id]
      })

    with :ok <- not_assistant(actor),
         {:ok, saved} <-
           Ash.update(intake, params,
             action: :apply_version,
             actor: actor,
             tenant: intake.tenant_id
           ),
         {:ok, version} <- version(saved, saved.version) do
      after_save(intake, saved, version)
      {:ok, %{intake: saved, version: version}}
    end
  end

  defp attributes(intake, values) do
    answers =
      values
      |> Enum.reject(fn {key, _} -> Map.has_key?(@parts, key) end)
      |> Enum.reduce(intake.answers || %{}, fn {key, value}, acc -> Map.put(acc, key, value) end)

    parts =
      for {key, value} <- values, attribute = Map.get(@parts, key), into: %{} do
        {attribute, value}
      end

    Map.put(parts, :answers, answers)
  end

  # An answer a message changed keeps the message as its source.
  defp sourced(attrs, intake, values, %{"kind" => "message", "message_id" => id})
       when is_binary(id) do
    sources =
      values
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(@parts, &1))
      |> Enum.reduce(intake.answer_sources || %{}, &Map.put(&2, &1, id))

    Map.put(attrs, :answer_sources, sources)
  end

  defp sourced(attrs, _intake, _values, _source), do: attrs

  defp coming(intake, actor, values, marks, why, starts_on, source, today) do
    changes =
      for {key, to} <- changed(intake, values), into: %{} do
        {key, %{"from" => value(intake, key), "to" => to, "by" => get_in(marks, [key, "by"])}}
      end

    with :ok <- may_change(intake, actor),
         :ok <- versioned(intake),
         {:ok, coming} <-
           Ash.create(
             IntakeVersion,
             %{
               intake_id: intake.id,
               state: :coming,
               why: why,
               starts_on: starts_on,
               changes: changes,
               decision_keys: decision_keys(intake, Map.keys(changes)),
               source: source || %{"kind" => "person"},
               author_name: name(actor),
               saved_by_id: user_id(actor)
             },
             actor: SystemActor.new(),
             tenant: intake.tenant_id
           ) do
      coming = maybe_task_ahead(intake, coming, today)
      {:ok, %{intake: intake, coming: coming}}
    end
  end

  @doc "Moves a coming change to another day; a day not after today makes it current now."
  @spec reschedule(IntakeVersion.t(), Intake.t(), term(), Date.t()) ::
          {:ok, IntakeVersion.t() | map()} | {:error, term()}
  def reschedule(%IntakeVersion{state: :coming} = coming, intake, actor, %Date{} = day) do
    with :ok <- may_change(intake, actor) do
      if Date.after?(day, Date.utc_today()) do
        Ash.update(coming, %{starts_on: day},
          actor: SystemActor.new(),
          tenant: intake.tenant_id
        )
      else
        make_current(coming, intake, actor)
      end
    end
  end

  def reschedule(_version, _intake, _actor, _day), do: {:error, "only a coming change has a day"}

  @doc "Withdraws a coming change before its day."
  @spec withdraw(IntakeVersion.t(), Intake.t(), term()) :: :ok | {:error, term()}
  def withdraw(%IntakeVersion{state: :coming} = coming, intake, actor) do
    with :ok <- may_change(intake, actor) do
      Ash.destroy(coming, actor: SystemActor.new(), tenant: intake.tenant_id)
    end
  end

  def withdraw(_version, _intake, _actor), do: {:error, "only a coming change can be withdrawn"}

  # A coming change on its day: what it named, over the request as it is now.
  defp make_current(coming, intake, actor) do
    values = Map.new(coming.changes, fn {key, change} -> {key, change["to"]} end)
    marks = Map.new(coming.changes, fn {key, change} -> {key, %{"by" => change["by"]}} end)

    if changed(intake, values) == %{} do
      # Someone made the same change since: nothing is left to make current.
      Logger.info("Requests: coming change #{coming.id} of #{intake.id} changes nothing now")
      Ash.destroy(coming, actor: SystemActor.new(), tenant: intake.tenant_id)
    else
      apply_values(intake, actor, values, marks,
        why: coming.why,
        source: coming.source,
        coming_id: coming.id
      )
    end
  end

  @doc """
  Makes every coming change whose day has come the next version of its
  request, and gives the builders their tasks ahead of the changes still
  coming: what `Workers.ComingChangesWorker` runs. Answers how many were
  made current.
  """
  @spec apply_due(Date.t()) :: non_neg_integer()
  def apply_due(today \\ Date.utc_today()) do
    ahead = Date.add(today, @ahead_days)

    IntakeVersion
    |> Ash.Query.filter(state == :coming and (starts_on <= ^today or task_made == false))
    |> Ash.Query.filter(starts_on <= ^ahead)
    |> Ash.Query.sort(starts_on: :asc, inserted_at: :asc)
    |> Ash.read(actor: SystemActor.new(), authorize?: false)
    |> case do
      {:ok, comings} ->
        Enum.count(comings, &safe_due(&1, today))

      {:error, error} ->
        Logger.error("Requests: failed to read the coming changes: #{inspect(error)}")
        0
    end
  end

  # One request that raises must not stop the rest of the batch.
  defp safe_due(coming, today) do
    due(coming, today)
  rescue
    error ->
      Logger.error(
        "Requests: coming change #{coming.id} raised: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      false
  end

  defp due(coming, today) do
    case Ash.get(Intake, coming.intake_id, actor: SystemActor.new(), tenant: coming.tenant_id) do
      {:ok, intake} ->
        if Date.after?(coming.starts_on, today) do
          maybe_task_ahead(intake, coming, today)
          false
        else
          case make_current(coming, intake, SystemActor.new()) do
            {:ok, _} ->
              true

            :ok ->
              false

            {:error, error} ->
              Logger.error(
                "Requests: coming change #{coming.id} of #{intake.id} not made current: #{inspect(error)}"
              )

              false
          end
        end

      {:error, error} ->
        Logger.error(
          "Requests: failed to read the request of coming change #{coming.id}: #{inspect(error)}"
        )

        false
    end
  end

  # ---- After a save --------------------------------------------------------

  defp after_save(_before, saved, version) do
    if version.decision_keys != [] and saved.status not in [:draft, :declined],
      do: Mail.yes_asked_again(saved)

    if built_something?(saved), do: task_to_bring_up(saved, version)
    :ok
  end

  @doc "Whether something was built from the request, so a new version is not built yet."
  @spec built_something?(Intake.t()) :: boolean()
  def built_something?(%Intake{} = intake) do
    intake.status in [:in_progress, :built] or intake.built_version != nil or
      links_built?(intake)
  end

  defp links_built?(intake) do
    Alternera.Intakes.IntakeLink
    |> Ash.Query.filter(intake_id == ^intake.id and not is_nil(built_version))
    |> Ash.exists?(actor: SystemActor.new(), tenant: intake.tenant_id)
  end

  # One open task per request brings what was built up to the newest version.
  defp task_to_bring_up(intake, version) do
    title = "Bring #{built_name(intake)} up to version #{version.number}"

    Alternera.Work.Task
    |> Ash.Query.filter(
      intake_id == ^intake.id and not is_nil(request_version) and state != :done
    )
    |> Ash.read(actor: SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      {:ok, [task | _]} ->
        Ash.update(task, %{title: title, request_version: version.number},
          action: :edit,
          actor: SystemActor.new(),
          tenant: intake.tenant_id
        )

      {:ok, []} ->
        Ash.create(
          Alternera.Work.Task,
          %{
            title: title,
            notes: "Version #{version.number} of the request was saved: #{version.why}",
            intake_id: intake.id,
            assignee_user_id: intake.assignee_id,
            request_version: version.number
          },
          action: :add,
          actor: SystemActor.new(),
          tenant: intake.tenant_id
        )

      error ->
        error
    end
    |> case do
      {:ok, _task} ->
        :ok

      {:error, error} ->
        Logger.error("Requests: failed to give #{intake.id}'s builder a task: #{inspect(error)}")
        :ok
    end
  end

  defp maybe_task_ahead(intake, %IntakeVersion{task_made: false} = coming, today) do
    if Date.compare(Date.add(coming.starts_on, -@ahead_days), today) != :gt do
      day = Calendar.strftime(coming.starts_on, "%-d %b")

      with {:ok, _task} <-
             Ash.create(
               Alternera.Work.Task,
               %{
                 title: "Get #{built_name(intake)} ready for the change on #{day}",
                 notes: "A coming change of the request starts on #{day}: #{coming.why}",
                 intake_id: intake.id,
                 assignee_user_id: intake.assignee_id,
                 due_on: coming.starts_on,
                 request_change_id: coming.id
               },
               action: :add,
               actor: SystemActor.new(),
               tenant: intake.tenant_id
             ),
           {:ok, coming} <-
             Ash.update(coming, %{task_made: true},
               actor: SystemActor.new(),
               tenant: intake.tenant_id
             ) do
        coming
      else
        {:error, error} ->
          Logger.error(
            "Requests: failed to give #{intake.id}'s builder a task for coming change #{coming.id}: #{inspect(error)}"
          )

          coming
      end
    else
      coming
    end
  end

  defp maybe_task_ahead(_intake, coming, _today), do: coming

  @doc """
  Marks the request's open tasks to bring what was built up to a version
  done, once every linked object is built against at least that version.
  """
  @spec close_built_tasks(Intake.t()) :: :ok
  def close_built_tasks(%Intake{} = intake) do
    actor = SystemActor.new()

    with {:ok, links} <-
           Alternera.Intakes.IntakeLink
           |> Ash.Query.filter(intake_id == ^intake.id)
           |> Ash.read(actor: actor, tenant: intake.tenant_id),
         lowest when is_integer(lowest) <-
           links |> Enum.map(&(&1.built_version || 0)) |> Enum.min(fn -> nil end),
         {:ok, tasks} <-
           Alternera.Work.Task
           |> Ash.Query.filter(
             intake_id == ^intake.id and not is_nil(request_version) and
               request_version <= ^lowest and state != :done
           )
           |> Ash.read(actor: actor, tenant: intake.tenant_id) do
      Enum.each(tasks, fn task ->
        case Ash.update(task, %{state: :done}, action: :set_state, actor: actor) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.error("Requests: failed to close task #{task.id}: #{inspect(error)}")
        end
      end)
    else
      nil ->
        :ok

      {:error, error} ->
        Logger.error(
          "Requests: failed to close the built tasks of #{intake.id}: #{inspect(error)}"
        )

        :ok
    end
  end

  # What was built is named by its first link, else the request itself.
  defp built_name(intake) do
    Alternera.Intakes.IntakeLink
    |> Ash.Query.filter(intake_id == ^intake.id and kind == :pipeline)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      {:ok, %{target_name: name}} when is_binary(name) -> name
      _ -> "\"#{intake.title}\""
    end
  end

  # ---- Reading ------------------------------------------------------------

  @doc """
  The request's versions, newest first, and its coming changes, soonest
  first: `{:ok, %{saved: [...], coming: [...]}}`.
  """
  @spec list(Intake.t(), term()) :: {:ok, %{saved: list(), coming: list()}} | {:error, term()}
  def list(%Intake{} = intake, actor) do
    IntakeVersion
    |> Ash.Query.filter(intake_id == ^intake.id)
    |> Ash.read(actor: actor, tenant: intake.tenant_id)
    |> case do
      {:ok, versions} ->
        {coming, saved} = Enum.split_with(versions, &(&1.state == :coming))

        {:ok,
         %{
           saved: Enum.sort_by(saved, & &1.number, :desc),
           coming: Enum.sort_by(coming, &{&1.starts_on, &1.inserted_at}, fn a, b -> a <= b end)
         }}

      error ->
        error
    end
  end

  @doc "Version `number` of the request, or nil."
  @spec version(Intake.t(), integer()) :: {:ok, IntakeVersion.t() | nil} | {:error, term()}
  def version(%Intake{} = intake, number) do
    IntakeVersion
    |> Ash.Query.filter(intake_id == ^intake.id and number == ^number)
    |> Ash.read_one(actor: SystemActor.new(), tenant: intake.tenant_id)
  end

  @doc """
  What changed between two versions: key => `%{"from", "to"}`, the value
  before the first of them and after the second, for keys either changed.
  `versions` is a list of saved versions (any order).
  """
  @spec between([IntakeVersion.t()], integer(), integer()) :: map()
  def between(versions, from, to) do
    {low, high} = if from <= to, do: {from, to}, else: {to, from}

    versions
    |> Enum.filter(&(&1.number != nil and &1.number > low and &1.number <= high))
    |> Enum.sort_by(& &1.number)
    |> Enum.reduce(%{}, fn version, acc ->
      Enum.reduce(version.changes, acc, fn {key, change}, acc ->
        Map.update(acc, key, %{"from" => change["from"], "to" => change["to"]}, fn kept ->
          Map.put(kept, "to", change["to"])
        end)
      end)
    end)
    |> Enum.reject(fn {_key, change} -> same?(change["from"], change["to"]) end)
    |> Map.new()
  end

  @doc """
  What a version changed, key by key, against the request before it:
  `%{key => %{"from", "to", "by"}}` from the changeset of `:apply_version`.
  """
  @spec diff(Intake.t(), Ash.Changeset.t(), map()) :: map()
  def diff(%Intake{} = before, changeset, marks) do
    answers = Ash.Changeset.get_attribute(changeset, :answers) || %{}
    old_answers = before.answers || %{}

    answer_keys = (Map.keys(answers) ++ Map.keys(old_answers)) |> Enum.uniq()

    answer_changes =
      for key <- answer_keys,
          not same?(Map.get(old_answers, key), Map.get(answers, key)),
          into: %{},
          do: {key, change(Map.get(old_answers, key), Map.get(answers, key), marks, key)}

    part_changes =
      for {key, attribute} <- @parts,
          from = Map.get(before, attribute),
          to = Ash.Changeset.get_attribute(changeset, attribute),
          not same?(from, to),
          into: %{},
          do: {key, change(from, to, marks, key)}

    Map.merge(answer_changes, part_changes)
  end

  defp change(from, to, marks, key),
    do: %{"from" => from, "to" => to, "by" => get_in(marks, [key, "by"])}

  @doc """
  The keys among `keys` that change the deciders' decision, as the request's
  type version marks them (`IntakeTypeVersion.decision_keys`).
  """
  @spec decision_keys(Intake.t(), [String.t()]) :: [String.t()]
  def decision_keys(_intake, []), do: []

  def decision_keys(%Intake{} = intake, keys) do
    marked = marked_keys(intake)
    Enum.filter(keys, &(&1 in marked))
  end

  @doc "The keys the request's type version marks as changing the decision."
  @spec marked_keys(Intake.t()) :: [String.t()]
  def marked_keys(%Intake{intake_type_version: %IntakeTypeVersion{decision_keys: keys}}),
    do: keys

  def marked_keys(%Intake{} = intake) do
    case Ash.get(IntakeTypeVersion, intake.intake_type_version_id,
           actor: SystemActor.new(),
           tenant: intake.tenant_id
         ) do
      {:ok, version} ->
        version.decision_keys

      {:error, error} ->
        Logger.error(
          "Requests: failed to read what changes the decision on #{intake.id}: #{inspect(error)}"
        )

        ["_systems", "_data_rows"]
    end
  end

  @doc "Whether two answer values are the same (nil and empty are)."
  @spec same?(term(), term()) :: boolean()
  def same?(a, b), do: empty(a) == empty(b)

  defp empty(value) when value in [nil, "", [], %{}], do: nil
  defp empty(value), do: value

  # ---- Who may ------------------------------------------------------------

  @doc "Whether `actor` may change the request (join or save its draft change)."
  @spec may_change?(Intake.t(), term()) :: boolean()
  def may_change?(intake, actor), do: may_change(intake, actor) == :ok

  defp may_change(intake, actor) do
    cond do
      match?(%{system: true}, actor) ->
        :ok

      assistant?(actor) ->
        {:error, "the assistant suggests changes on messages; a person saves them"}

      Ash.can?({intake, :apply_version}, actor, tenant: intake.tenant_id) ->
        :ok

      true ->
        {:error, "only its requester, its builder or a tenant admin can change this request"}
    end
  end

  defp not_assistant(actor) do
    if assistant?(actor),
      do: {:error, "the assistant suggests changes on messages; a person saves them"},
      else: :ok
  end

  defp versioned(%Intake{version: version}) when version >= 1, do: :ok

  defp versioned(_intake),
    do: {:error, "a draft is changed directly until it is submitted"}

  defp assistant?(actor) do
    match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))
  end

  defp name(%{system: true}), do: "Alternera"

  defp name(actor) do
    case actor do
      %{name: name} when is_binary(name) and name != "" ->
        name

      %{email: email} when not is_nil(email) ->
        to_string(email)

      _ ->
        case ApiKey.from_actor(actor) do
          %{name: name} when is_binary(name) -> name
          _ -> "Someone"
        end
    end
  end

  defp user_id(actor) do
    case ActorRoles.user_id(actor) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp trim(nil), do: nil
  defp trim(text) when is_binary(text), do: String.trim(text)
end
