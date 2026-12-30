defmodule Alternera.Intakes.Versions do
  @moduledoc """
  A request that keeps changing: its history and its coming changes,
  shared by the request page, the MCP tools, accepted suggestions, the
  import and `Workers.ComingChangesWorker`.

  ## Writing

  Before the first submit the whole request is a draft and is written
  directly (`Submissions.save/4`), without a history. After it, `write/4`
  writes a change to the request at once, whoever makes it: its requester,
  its builder, a tenant admin or the assistant working for one of them.
  Nothing waits to be saved or approved, and no reason is asked for.

  Every write after the first submit is kept as a revision
  (`IntakeVersion`, through the request's `:apply_version` action and
  `Changes.RecordVersion`): what each key was before and after, who
  changed it and when. One person's changes within `group_minutes/0`
  minutes fold into one revision, unless something happened to the
  request in between (its status moved, a yes was given). The revision
  numbers are internal: they order the history and tie a yes, a link and
  a build to the request as it was. People see dates, and a version
  number only where the request was built (`Intake.build_number`, stamped
  by `Changes.StampBuilt`).

  ## Coming changes

  A write with a `starts_on` day after today makes a coming change
  instead: nothing changes yet, and `apply_due/1` writes it on its day,
  only what it named, over the request as it is then.

  ## After a write

    * when it changes what the type marks "changes the decision"
      (`IntakeTypeVersion.decision_keys`, the systems and the data that
      moves by default), the deciders whose yes it makes stale are asked
      again (`Intakes.Mail.yes_asked_again/1`); their earlier yes no
      longer counts (`Intakes.Owners`), and a release built against it
      waits for it (`Intakes.ReleaseGate`);
    * when something was built from the request, its builder gets a task
      to bring it up to date (one open task per request, moved to the
      newest revision).

  A coming change gives the builder a task `@ahead_days` days before its
  day (at once when that is already past).

  Every call runs as `actor`: a write is refused unless the actor may
  change the request (`Intake`'s `:apply_version` policy).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Changes.InTenant
  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeTypeVersion
  alias Alternera.Intakes.IntakeVersion
  alias Alternera.Intakes.Mail
  alias Alternera.SystemActor

  @parts %{
    "_title" => :title,
    "_description" => :description,
    "_systems" => :systems,
    "_flows" => :flows,
    "_data_rows" => :data_rows,
    "_scenario_changes" => :scenario_changes,
    "_estimate_wanted" => :estimate_wanted
  }

  @part_labels %{
    "_title" => "Title",
    "_description" => "What it is for",
    "_systems" => "Systems",
    "_flows" => "What happens",
    "_data_rows" => "Data that moves",
    "_scenario_changes" => "Scenarios",
    "_estimate_wanted" => "An estimate before the build"
  }

  @ahead_days 14

  # One person's changes within this many minutes fold into one revision.
  @group_minutes 30

  @doc "The keys of a request's parts that are not answers, each to its attribute."
  def parts, do: @parts

  @doc "How many days before its day a coming change gives the builder a task."
  def ahead_days, do: @ahead_days

  @doc "Minutes within which one person's changes fold into one revision."
  def group_minutes, do: @group_minutes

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

  # ---- Saving --------------------------------------------------------------

  @doc """
  Writes `values` (key => new value: an answer's key or one of
  `parts/0`) to the request at once as `actor`. `opts`: `:why` (optional),
  `:starts_on` (a `Date`; a day after today makes it a coming change),
  `:source` (`%{"kind" => "message", "message_id" => id}` for an accepted
  suggestion; the assistant's writes are `"assistant"`, the rest
  `"person"`). `{:ok, %{intake:, version:}}`, the version nil when
  nothing differed; `{:ok, %{intake:, coming:}}` for a coming change.
  """
  @spec write(Intake.t(), term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def write(%Intake{} = intake, actor, values, opts \\ []) when is_map(values) do
    values = Map.new(values, fn {key, value} -> {to_string(key), value} end)
    mark = %{"by" => name(actor), "by_id" => user_id(actor)}
    marks = Map.new(values, fn {key, _} -> {key, mark} end)
    why = opts |> Keyword.get(:why) |> trim()
    starts_on = Keyword.get(opts, :starts_on)
    today = Keyword.get(opts, :today, Date.utc_today())
    source = opts[:source] || default_source(actor)

    with :ok <- may_change(intake, actor),
         :ok <- versioned(intake) do
      cond do
        changed(intake, values) == %{} ->
          {:ok, %{intake: intake, version: nil}}

        match?(%Date{}, starts_on) and Date.after?(starts_on, today) ->
          coming(intake, actor, values, marks, blank(why), starts_on, source, today)

        true ->
          apply_values(intake, actor, values, marks, why: blank(why), source: source)
      end
    end
  end

  defp default_source(actor),
    do: if(assistant?(actor), do: %{"kind" => "assistant"}, else: %{"kind" => "person"})

  defp blank(""), do: nil
  defp blank(why), do: why

  defp changed(intake, values),
    do:
      for(
        {key, value} <- values,
        not same_rows?(key, value(intake, key), value),
        into: %{},
        do: {key, value}
      )

  # Flows and data rows carry an id each (`Changes.NormalizeRows`); rows
  # that come without theirs (a form, a tool) are the same when all else
  # is, and keep the ids they have when they are written.
  defp same_rows?(key, held, rows) when key in ["_flows", "_data_rows"] and is_list(rows) do
    if Enum.any?(rows, &(is_map(&1) and (is_map_key(&1, "id") or is_map_key(&1, :id)))),
      do: same?(held, rows),
      else: same?(for(row <- List.wrap(held), do: Map.delete(row, "id")), rows)
  end

  defp same_rows?(_key, held, value), do: same?(held, value)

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

    with {:ok, saved} <-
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

    with {:ok, coming} <-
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

  @doc """
  Undoes saved version `number`: each answer it changed goes back to its
  value before it, as the request's next version (its history keeps the
  version undone and the undo). Only that version is reversed: the
  changes after it stay. Refused, with nothing changed, as
  `{:error, {:changed_since, keys}}` when a later change touched an
  answer it changed (undoing it would overwrite that later change).
  """
  @spec undo(Intake.t(), term(), integer()) :: {:ok, map()} | {:error, term()}
  def undo(%Intake{} = intake, actor, number) when is_integer(number) do
    with {:ok, %IntakeVersion{state: :saved, changes: changes} = version} <-
           version(intake, number),
         :ok <- unchanged_since(intake, changes) do
      values = Map.new(changes, fn {key, change} -> {key, change["from"]} end)

      write(intake, actor, values,
        why:
          "Undid #{version.author_name || "someone"}'s change of #{Calendar.strftime(version.inserted_at, "%-d %b")}",
        source: %{"kind" => "undo", "version" => number}
      )
    else
      {:ok, nil} -> {:error, "version #{number} is not there"}
      {:ok, %IntakeVersion{}} -> {:error, "only a saved change can be undone"}
      error -> error
    end
  end

  @doc """
  Puts the request back as it was right after saved version `number`:
  every answer a later version changed goes back to its value then, as
  the request's next version (the later versions stay in its history).
  Coming changes are left as they are. Nothing to do when no later
  version changed anything.
  """
  @spec restore(Intake.t(), term(), integer()) :: {:ok, map()} | {:error, term()}
  def restore(%Intake{} = intake, actor, number) when is_integer(number) do
    with {:ok, %IntakeVersion{state: :saved}} <- version(intake, number),
         {:ok, %{saved: saved}} <- list(intake, actor) do
      values =
        saved
        |> between(number, intake.version)
        |> Map.new(fn {key, change} -> {key, change["from"]} end)

      write(intake, actor, values,
        why: "Back to version #{number}",
        source: %{"kind" => "restore", "version" => number}
      )
    else
      {:ok, nil} -> {:error, "version #{number} is not there"}
      {:ok, %IntakeVersion{}} -> {:error, "only a saved version can be restored"}
      error -> error
    end
  end

  @doc """
  A saved version's steps, oldest first: each save folded into it, as
  `%{"at", "changes"}`. A version from before steps were kept is one step,
  its whole `changes`.
  """
  @spec steps(IntakeVersion.t()) :: [map()]
  def steps(%IntakeVersion{steps: [_ | _] = steps}), do: steps

  def steps(%IntakeVersion{} = version),
    do: [%{"at" => version.applied_at || version.inserted_at, "changes" => version.changes}]

  @doc """
  Undoes one step (`index`, from 0) of saved version `number`: as
  `undo/3`, for the answers that step changed, back to their value before
  it. Refused as `{:error, {:changed_since, keys}}` when a later save
  changed one of them, in the same version or after it.
  """
  @spec undo_step(Intake.t(), term(), integer(), integer()) :: {:ok, map()} | {:error, term()}
  def undo_step(%Intake{} = intake, actor, number, index)
      when is_integer(number) and is_integer(index) do
    with {:ok, %IntakeVersion{state: :saved} = version} <- version(intake, number),
         %{"changes" => changes} <- Enum.at(steps(version), index),
         :ok <- unchanged_since(intake, changes) do
      values = Map.new(changes, fn {key, change} -> {key, change["from"]} end)

      write(intake, actor, values,
        why: "Undid one step of #{version.author_name || "someone"}'s change",
        source: %{"kind" => "undo", "version" => number, "step" => index}
      )
    else
      {:ok, nil} -> {:error, "version #{number} is not there"}
      {:ok, %IntakeVersion{}} -> {:error, "only a saved change can be undone"}
      nil -> {:error, "that step is not there"}
      error -> error
    end
  end

  defp unchanged_since(intake, changes) do
    case for({key, change} <- changes, not same?(value(intake, key), change["to"]), do: key) do
      [] -> :ok
      keys -> {:error, {:changed_since, Enum.sort(keys)}}
    end
  end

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
        # A tenant that does not use Requests keeps its coming changes for
        # when it does again (`Alternera.TenantFeatures`).
        comings
        |> Enum.reject(&Alternera.TenantFeatures.off?(&1.tenant_id, :requests))
        |> Enum.count(&safe_due(&1, today))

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

  # The deciders are asked again only when this write made their yes
  # stale: a change folded into a revision that already did asks nobody
  # twice.
  defp after_save(before, saved, version) do
    if (saved.decision_version || 0) > (before.decision_version || 0) and
         saved.status not in [:draft, :declined],
       do: Mail.yes_asked_again(saved)

    if built_something?(saved), do: task_to_bring_up(saved, version)
    :ok
  end

  @doc "Whether something was built from the request, so a later change is not built yet."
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

  # One open task per request brings what was built up to date, moved to
  # the newest revision.
  defp task_to_bring_up(intake, version) do
    title = "Bring #{built_name(intake)} up to date"

    Alternera.Work.Task
    |> Ash.Query.filter(
      intake_id == ^intake.id and not is_nil(request_version) and state != :done
    )
    |> Ash.read(actor: SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      {:ok, [task | _]} ->
        attrs = %{title: title, request_version: version.number}

        attrs =
          if task.assignee_user_id || task.assignee_person_id,
            do: attrs,
            else: Map.put(attrs, :assignee_user_id, builder_of(intake))

        Ash.update(task, attrs,
          action: :edit,
          actor: SystemActor.new(),
          tenant: intake.tenant_id
        )

      {:ok, []} ->
        Ash.create(
          Alternera.Work.Task,
          %{
            title: title,
            notes: changed_note(intake, version),
            intake_id: intake.id,
            assignee_user_id: builder_of(intake),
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

  defp changed_note(intake, version) do
    built =
      if (intake.build_number || 0) > 0,
        do: "version #{intake.build_number} was built",
        else: "it was built"

    case version.why do
      nil -> "The request changed after #{built}."
      why -> "The request changed after #{built}: #{why}"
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
                 notes:
                   "A coming change of the request starts on #{day}" <>
                     if(coming.why, do: ": #{coming.why}", else: "."),
                 intake_id: intake.id,
                 assignee_user_id: builder_of(intake),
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

  @doc """
  Marks every object linked to the request that is built against an
  older version than `version` (or against none of its own, so the
  request's) as built against `version`: its task to bring what was built
  up to that version is done (`Work.Changes.BringRequestUp`).
  """
  @spec built_up_to(Ecto.UUID.t(), Ecto.UUID.t(), pos_integer()) :: :ok
  def built_up_to(tenant_id, intake_id, version) do
    actor = SystemActor.new()

    Alternera.Intakes.IntakeLink
    |> Ash.Query.filter(
      intake_id == ^intake_id and (is_nil(built_version) or built_version < ^version)
    )
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, links} ->
        Enum.each(links, fn link ->
          case Ash.update(link, %{built_version: version},
                 action: :built_against,
                 actor: actor,
                 tenant: tenant_id
               ) do
            {:ok, _link} ->
              :ok

            {:error, error} ->
              Logger.error(
                "Requests: failed to mark link #{link.id} of #{intake_id} as built against #{version}: #{inspect(error)}"
              )
          end
        end)

      {:error, error} ->
        Logger.error(
          "Requests: failed to read the links of #{intake_id} to bring them up to #{version}: #{inspect(error)}"
        )
    end

    :ok
  end

  # Who brings what was built up to date: the request's builder, else
  # whoever last marked it as built (the hand-over), so the task reaches
  # someone's Waiting for you. A request built by a client or the system,
  # with no builder, leaves it unassigned.
  # Who a task about what was built is given to; nobody when they have left
  # the tenant since, so the task is made all the same.
  defp builder_of(intake) do
    id = built_by(intake)
    if InTenant.user?(id, intake.tenant_id), do: id
  end

  defp built_by(%Intake{assignee_id: id}) when not is_nil(id), do: id

  defp built_by(intake) do
    Alternera.Intakes.IntakeEvent
    |> Ash.Query.filter(
      intake_id == ^intake.id and kind == :status and to_status == :built and
        not is_nil(actor_id)
    )
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(actor: SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      {:ok, [event]} ->
        event.actor_id

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error("Requests: failed to read who built #{intake.id}: #{inspect(error)}")
        nil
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

    # A part is compared once it has a value on both sides; a yes or no
    # (`_estimate_wanted`) always has one.
    part_changes =
      for {key, attribute} <- @parts,
          {from, to} =
            {Map.get(before, attribute), Ash.Changeset.get_attribute(changeset, attribute)},
          (is_boolean(from) or from) && (is_boolean(to) or to),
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

  @doc "Whether `actor` may change the request."
  @spec may_change?(Intake.t(), term()) :: boolean()
  def may_change?(intake, actor), do: may_change(intake, actor) == :ok

  defp may_change(intake, actor) do
    cond do
      match?(%{system: true}, actor) ->
        :ok

      Ash.can?({intake, :apply_version}, actor, tenant: intake.tenant_id) ->
        :ok

      true ->
        {:error, "only its requester, its builder or a tenant admin can change this request"}
    end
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
        MemberName.shown(actor)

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
