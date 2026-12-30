defmodule Alternera.Alerts.DraftRules do
  @moduledoc """
  A pipeline's own alert rules as a request's draft of it will make them
  (`Alerts.DraftRule`): changed, new and removed rules, which take effect
  with the pipeline's change and not before.

  ## Which rules

  Those about the pipeline and nothing else: on all of its calls (scope
  `:pipeline`) or only on calls it makes (`made_by`), before and after the
  change. A rule about a system, a host or all traffic watches other
  pipelines' calls too, so it is changed under Rules alone.

  ## What a draft says

  A row keeps the rule as it was (`base`) and the fields the draft sets.
  Read again it is laid over the rule as it is now (`of_draft/2`), so what
  somebody else changes in another field meanwhile stays. The same field
  changed in both places is a conflict (`conflicts/2`), and so is a removed
  rule somebody changed, or a changed rule somebody removed or moved to other
  calls: a person says which holds (`resolve/3`) before the change can go
  live. Fields that only mean something together count as one (`@together`).

  The rule as it is now is the live one with the changes that wait for the
  pipeline's next release on it (`in_order/2`): they go live before the
  draft does, in the order they were put in.

  ## Going live

  When the draft is put into its pipeline, its rows wait for the revision it
  was saved as (`put_in/3`). A row goes live (`settle/3`) when the
  environment its rule watches runs that revision or a later: at once where
  it follows saves, else with the release. A release takes only what it makes
  due: a change its environment ran already (release control was off in
  between, say) waits for `settle_now/3`. All of this is asked in the transaction
  that makes the pipeline live, and refused, all of it undone, unless the
  actor is a person who is a tenant admin: a developer may prepare a rule and
  not make it live, an assistant conversation never may, and a release that
  comes by itself (from git) has nobody who could. A rollback leaves the
  rules as they are (`Pipelines.GoesLive`).
  """

  @behaviour Alternera.Pipelines.GoesLive

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.DraftRule
  alias Alternera.Alerts.Live
  alias Alternera.Alerts.OwnRule
  alias Alternera.Alerts.Settings
  alias Alternera.Checks.ActorRoles
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Changes.AnnounceRequestDraft
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.SystemActor
  alias Ash.Error.Forbidden
  alias Ash.Error.Unknown.UnknownError

  @atoms ~w(scope compare unit answer urgency)

  # Changed in both places if any of them is: which calls, how many, and which
  # answers.
  @together [
    ~w(scope system_id ref ref_name made_by),
    ~w(compare amount unit),
    ~w(answer status slower_ms)
  ]

  @typedoc """
  A rule as a draft (or a change that waits) will make it. `rule` is the rule
  with the change, a removed one as it is; `was` the live rule, nil for a new
  one and one that is gone; `row` the change, nil for a rule left alone.
  """
  @type entry :: %{
          rule: OwnRule.t(),
          was: OwnRule.t() | nil,
          row: DraftRule.t() | nil,
          conflicts: conflicts()
        }

  @typedoc "The fields both changed, or that the rule was removed or is not about the pipeline now."
  @type conflicts :: [String.t()] | :gone | :moved

  @typedoc "A change in short (`by_draft/3`); `at` says when it was last changed (`stamp/1`)."
  @type summary :: %{
          id: String.t(),
          at: DateTime.t(),
          name: String.t(),
          kind: :add | :change | :remove,
          fields: [String.t()]
        }

  # ── reading ─────────────────────────────────────────────────────────────

  @doc "Whether an own rule is about the pipeline, so that a draft of it may change the rule."
  @spec about?(map(), String.t()) :: boolean()
  def about?(rule, pipeline_id) do
    id = to_string(pipeline_id)
    (rule.scope == :pipeline and rule.ref == id) or rule.made_by == id
  end

  @doc "The pipeline's rules as `draft` will make them, by name, the removed ones too."
  @spec of_draft(RequestDraft.t(), term()) :: {:ok, [entry()]} | {:error, term()}
  def of_draft(%RequestDraft{} = draft, actor) do
    with {:ok, rows} <- rows(draft, actor),
         {:ok, now} <- standing(draft.tenant_id, draft.pipeline_id, actor) do
      changed = MapSet.new(rows, & &1.rule_id)

      now =
        for {id, rule} <- now,
            about?(rule, draft.pipeline_id) or id in changed,
            do: rule

      {:ok, entries(now, rows, draft.tenant_id)}
    end
  end

  @doc "The changes a draft holds, as `of_draft/2` has them, without the rules left alone."
  @spec changed(RequestDraft.t(), term()) :: {:ok, [entry()]} | {:error, term()}
  def changed(%RequestDraft{} = draft, actor) do
    with {:ok, entries} <- of_draft(draft, actor), do: {:ok, Enum.filter(entries, & &1.row)}
  end

  @doc "The changes that wait for one of `pipeline_ids` to go live, oldest first."
  @spec waiting(String.t(), [String.t()], term()) :: {:ok, [entry()]} | {:error, term()}
  def waiting(tenant_id, pipeline_ids, actor) do
    with {:ok, [_ | _] = rows} <- waiting_rows(tenant_id, pipeline_ids, actor: actor),
         {:ok, live} <- Settings.own_rules(tenant_id, actor) do
      {:ok, for({row, now} <- in_order(rows, by_id(live)), do: entry(row, now, tenant_id))}
    end
  end

  @doc "Those of the waiting `rows` that a release of `selection` (pipeline id => revision) makes live."
  @spec of_release([DraftRule.t()], map()) :: [DraftRule.t()]
  def of_release(rows, selection), do: Enum.filter(rows, &runs?(&1, selection))

  @doc """
  What each of the drafts `ids` changes, by the draft's id, without reading
  the live rules: a rule's name, what is done with it, and the fields a changed
  one sets. A draft that changes none is left out.
  """
  @spec by_draft([String.t()], String.t(), term()) ::
          {:ok, %{String.t() => [summary()]}} | {:error, term()}
  def by_draft([], _tenant_id, _actor), do: {:ok, %{}}

  def by_draft(ids, tenant_id, actor) do
    DraftRule
    |> Ash.Query.filter(request_draft_id in ^ids)
    |> Ash.Query.select([:request_draft_id, :name, :kind, :fields, :updated_at])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> logged("Reading the alert rules drafts change")
    |> case do
      {:ok, rows} -> {:ok, Enum.group_by(rows, & &1.request_draft_id, &summary/1)}
      {:error, error} -> {:error, error}
    end
  end

  defp summary(row) do
    fields = if row.kind == :change, do: row.fields |> Map.keys() |> Enum.sort(), else: []
    %{id: row.id, at: row.updated_at, name: row.name, kind: row.kind, fields: fields}
  end

  @doc """
  What `changes` (rows or summaries) are and when each was last changed, as
  one text: `put_in/4` refuses a draft whose rules are not those the person
  was asked about.
  """
  @spec stamp([map()]) :: String.t()
  def stamp(changes) do
    changes
    |> Enum.map(&"#{&1.id} #{DateTime.to_iso8601(at(&1))}")
    |> Enum.sort()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp at(%DraftRule{updated_at: at}), do: at
  defp at(%{at: at}), do: at

  defp rows(draft, actor) do
    DraftRule
    |> Ash.Query.filter(request_draft_id == ^draft.id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: draft.tenant_id)
    |> logged("Reading the alert rules of draft #{draft.id}")
  end

  defp waiting_rows(tenant_id, pipeline_ids, opts) do
    {lock, opts} = Keyword.pop(opts, :lock)

    query =
      DraftRule
      |> Ash.Query.filter(pipeline_id in ^pipeline_ids and not is_nil(revision))
      |> Ash.Query.sort(revision: :asc, put_in_at: :asc, inserted_at: :asc)

    if(lock, do: Ash.Query.lock(query, lock), else: query)
    |> Ash.read(Keyword.put(opts, :tenant, tenant_id))
    |> logged("Reading the alert rules that wait for #{inspect(pipeline_ids)}")
  end

  # The rules as they will be once what waits for the pipeline is live, by id.
  defp standing(tenant_id, pipeline_id, actor) do
    with {:ok, live} <- Settings.own_rules(tenant_id, actor),
         {:ok, waiting} <- waiting_rows(tenant_id, [pipeline_id], actor: actor),
         do: {:ok, after_all(waiting, by_id(live))}
  end

  defp by_id(rules), do: Map.new(rules, &{&1.id, &1})

  # Each change with the rule as the ones before it leave it, nil for none.
  defp in_order(rows, live) do
    {pairs, _after} =
      Enum.map_reduce(rows, live, fn row, now -> {{row, now[row.rule_id]}, made(row, now)} end)

    pairs
  end

  defp after_all(rows, live), do: Enum.reduce(rows, live, &made/2)

  defp made(%{kind: :remove, rule_id: id}, now), do: Map.delete(now, id)

  defp made(%{kind: :add, rule_id: id} = row, now),
    do: Map.put(now, id, laid_over(%OwnRule{id: id, tenant_id: row.tenant_id}, row.fields))

  defp made(%{kind: :change, rule_id: id} = row, now) do
    case now do
      %{^id => rule} -> %{now | id => laid_over(rule, row.fields)}
      _gone -> now
    end
  end

  defp entries(live, rows, tenant_id) do
    by_rule = Map.new(rows, &{&1.rule_id, &1})
    known = MapSet.new(live, & &1.id)

    kept =
      for rule <- live do
        case by_rule[rule.id] do
          nil -> %{rule: rule, was: rule, row: nil, conflicts: []}
          row -> entry(row, rule, tenant_id)
        end
      end

    # The new ones, and the changed ones somebody removed meanwhile.
    others = for row <- rows, row.rule_id not in known, do: entry(row, nil, tenant_id)
    Enum.sort_by(kept ++ others, &String.downcase(&1.rule.name))
  end

  defp entry(row, live, tenant_id) do
    rule =
      case {row.kind, live} do
        {:remove, %OwnRule{}} -> live
        {:change, %OwnRule{}} -> laid_over(live, row.fields)
        # New, or its rule is gone: what the row alone says.
        _alone -> laid_over(%OwnRule{id: row.rule_id, tenant_id: tenant_id}, whole(row))
      end

    %{rule: with_system(rule, live), was: live, row: row, conflicts: conflicts(row, live)}
  end

  defp whole(row), do: Map.merge(row.base, row.fields)

  @doc """
  What a row and the rule as it is now disagree on: the fields both changed,
  `:gone` when the rule was removed, `:moved` when it is not about the
  pipeline any more, `[]` for nothing. A removed rule that is changed
  meanwhile disagrees on what changed.
  """
  @spec conflicts(DraftRule.t(), OwnRule.t() | nil) :: conflicts()
  def conflicts(%{kind: :add}, _live), do: []
  def conflicts(%{kind: :remove}, nil), do: []
  def conflicts(%{kind: :change}, nil), do: :gone

  def conflicts(row, live) do
    now = plain(live)
    moved = for {field, was} <- row.base, now[field] != was, do: field

    cond do
      not about?(live, row.pipeline_id) -> :moved
      row.kind == :remove -> Enum.sort(moved)
      true -> moved |> Enum.flat_map(&both(&1, row, now)) |> Enum.uniq() |> Enum.sort()
    end
  end

  # What the row and the rule say differently of the fields that belong with
  # `field`, when the row changes any of them.
  defp both(field, row, now) do
    group = together(field)

    if Enum.any?(group, &Map.has_key?(row.fields, &1)),
      do: Enum.filter(group, &(whole(row)[&1] != now[&1])),
      else: []
  end

  defp together(field), do: Enum.find(@together, [field], &(field in &1))

  # ── a rule's fields as JSON ─────────────────────────────────────────────

  @doc "An own rule's fields as a row keeps them: text keys, JSON values."
  @spec plain(OwnRule.t()) :: map()
  def plain(rule),
    do: rule |> Map.take(Settings.own_fields()) |> Jason.encode!() |> Jason.decode!()

  defp laid_over(rule, fields) do
    fields =
      for {field, value} <- fields, key = field_key(field), into: %{} do
        {key, if(field in @atoms and is_binary(value), do: atom(value), else: value)}
      end

    struct(rule, fields)
  end

  defp field_key(field), do: Enum.find(Settings.own_fields(), &(Atom.to_string(&1) == field))

  # Every value a rule's atom fields take is an atom of `OwnRule`'s.
  defp atom(value), do: String.to_existing_atom(value)

  defp with_system(%{system_id: nil} = rule, _live), do: %{rule | system: nil}

  defp with_system(%{system_id: id} = rule, %{system_id: id, system: %{id: id} = system}),
    do: %{rule | system: system}

  defp with_system(rule, _live) do
    case Ash.load(rule, :system, tenant: rule.tenant_id, authorize?: false) do
      {:ok, rule} ->
        rule

      {:error, error} ->
        Logger.error("The system of alert rule #{rule.id} was not read: #{inspect(error)}")
        %{rule | system: nil}
    end
  end

  # ── writing ─────────────────────────────────────────────────────────────

  @doc """
  Changes a rule in `draft`, or adds one (`rule_id` nil): `attrs` as
  `Settings.update_own_rule/3` takes them, over the rule as the draft has it.
  A change that leaves the rule as it is live is no change any more.
  Refused with a text for a rule that is not about the pipeline.
  """
  @spec save(RequestDraft.t(), String.t() | nil, map(), term()) ::
          {:ok, entry()} | {:error, String.t() | term()}
  def save(%RequestDraft{} = draft, rule_id, attrs, actor) do
    write(draft, "Saving an alert rule in", actor, fn ->
      with {:ok, entry} <- held(draft, rule_id, actor),
           {:ok, attrs} <- Settings.own_attrs(attrs),
           {:ok, rule} <- checked(entry, attrs, draft),
           :ok <- about(rule, draft),
           {:ok, row} <- put(draft, entry, rule, actor) do
        saved(row, rule, entry, draft)
      end
    end)
  end

  @doc "Removes a rule in `draft`; one the draft added is simply gone."
  @spec remove(RequestDraft.t(), String.t(), term()) :: :ok | {:error, String.t() | term()}
  def remove(%RequestDraft{} = draft, rule_id, actor) do
    result =
      write(draft, "Removing an alert rule in", actor, fn ->
        case held(draft, rule_id, actor) do
          {:ok, %{row: %{kind: :add} = row}} ->
            destroy(row, actor)

          {:ok, %{row: %{} = row, was: nil}} ->
            destroy(row, actor)

          {:ok, %{row: row, was: was} = entry} ->
            fields = %{
              kind: :remove,
              name: was.name,
              environment_id: nil,
              base: plain(was),
              fields: %{}
            }

            with {:ok, row} <- upsert(draft, row, was.id, fields, actor),
                 do: {:ok, %{entry | row: row, rule: was}}

          error ->
            error
        end
      end)

    with {:ok, _entry} <- result, do: :ok
  end

  @doc "Takes one change back, in a draft or one that waits."
  @spec undo(DraftRule.t(), term()) :: :ok | {:error, term()}
  def undo(%DraftRule{} = row, actor) do
    with_draft(row, actor, fn -> destroy(row, actor) end)
  end

  @doc """
  Settles a conflict: `:mine` keeps what the row says over what the live rule
  says now, `:theirs` leaves the fields both changed as they are live (and a
  removed or gone rule alone).
  """
  @spec resolve(DraftRule.t(), :mine | :theirs, term()) :: :ok | {:error, term()}
  def resolve(%DraftRule{} = row, pick, actor) when pick in [:mine, :theirs] do
    with_draft(row, actor, fn ->
      with {:ok, now} <- before(row, actor) do
        settled(row, now, conflicts(row, now), pick, actor)
      end
    end)
  end

  # The rule a change is made on: a draft's comes after all that wait.
  defp before(row, actor) do
    with {:ok, waiting} <- waiting_rows(row.tenant_id, [row.pipeline_id], actor: actor),
         {:ok, live} <- Settings.own_rules(row.tenant_id, actor) do
      {:ok,
       waiting
       |> Enum.take_while(&(&1.id != row.id))
       |> after_all(by_id(live))
       |> Map.get(row.rule_id)}
    end
  end

  defp settled(_row, _live, [], _pick, _actor), do: :ok
  # Nothing of the pipeline's to change any more; a new rule can be made.
  defp settled(row, _live, gone, _pick, actor) when is_atom(gone), do: destroy(row, actor)
  defp settled(%{kind: :remove} = row, _live, _fields, :theirs, actor), do: destroy(row, actor)

  defp settled(row, live, fields, pick, actor) do
    now = plain(live)
    disputed = fields |> Enum.flat_map(&together/1) |> Enum.uniq()

    kept =
      if pick == :mine,
        do: Map.merge(row.fields, Map.take(whole(row), disputed)),
        else: Map.drop(row.fields, disputed)

    kept = Map.reject(kept, fn {field, value} -> now[field] == value end)

    if row.kind == :change and kept == %{} do
      destroy(row, actor)
    else
      with {:ok, _row} <-
             Ash.update(
               row,
               %{
                 base: now,
                 fields: kept,
                 environment_id: kept["environment_id"],
                 name: Map.get(kept, "name", live.name)
               },
               actor: actor,
               tenant: row.tenant_id
             ),
           do: :ok
    end
  end

  # The rule as the draft has it, or nothing yet for a new one.
  defp held(_draft, nil, _actor), do: {:ok, %{rule: nil, was: nil, row: nil, conflicts: []}}

  defp held(draft, rule_id, actor) do
    with {:ok, entries} <- of_draft(draft, actor) do
      case Enum.find(entries, &(&1.rule.id == rule_id)) do
        nil ->
          {:error,
           "This pipeline has no alert rule #{rule_id}. A draft changes only the rules on the " <>
             "pipeline's own calls; the others are changed under Rules."}

        entry ->
          {:ok, entry}
      end
    end
  end

  # The checks of a save of the rule itself, without writing it.
  defp checked(%{rule: nil}, attrs, draft) do
    OwnRule
    |> Ash.Changeset.for_create(:create, attrs, tenant: draft.tenant_id, authorize?: false)
    |> applied()
  end

  defp checked(%{rule: rule}, attrs, draft) do
    rule
    |> Ash.Changeset.for_update(:update, attrs, tenant: draft.tenant_id, authorize?: false)
    |> applied()
  end

  defp applied(changeset) do
    case Ash.Changeset.apply_attributes(changeset) do
      {:ok, rule} -> {:ok, rule}
      {:error, %{errors: errors}} -> {:error, Ash.Error.to_error_class(errors)}
    end
  end

  defp about(rule, draft) do
    if about?(rule, draft.pipeline_id) do
      :ok
    else
      {:error,
       "A draft changes only the alert rules on the pipeline's own calls: scope pipeline with " <>
         "its id as ref, or made_by its id."}
    end
  end

  # New: the whole rule under the id it will have.
  defp put(draft, %{was: nil, row: row}, rule, actor) do
    fields = %{
      kind: :add,
      name: rule.name,
      environment_id: rule.environment_id,
      base: %{},
      fields: plain(rule)
    }

    upsert(draft, row, (row && row.rule_id) || Ash.UUIDv7.generate(), fields, actor)
  end

  # Against the rule as the change was made on, so that a conflict stays one
  # until somebody settles it.
  defp put(draft, %{was: was, row: row}, rule, actor) do
    {base, fields} = change_of(row, plain(was), plain(rule))

    cond do
      fields != %{} ->
        change = %{
          kind: :change,
          name: rule.name,
          environment_id: fields["environment_id"],
          base: base,
          fields: fields
        }

        upsert(draft, row, was.id, change, actor)

      row ->
        with :ok <- destroy(row, actor), do: {:ok, nil}

      true ->
        {:ok, nil}
    end
  end

  # The fields the change set before stay in it, also where the rule has
  # come to the same value since.
  defp change_of(%{kind: :change} = row, now, wanted) do
    before = Map.merge(now, row.fields)
    fields = Map.take(wanted, Map.keys(row.fields) ++ touched(before, wanted))
    {row.base, Map.reject(fields, fn {f, v} -> v == now[f] and v == row.base[f] end)}
  end

  defp change_of(_none_or_removed, now, wanted),
    do: {now, Map.take(wanted, touched(now, wanted))}

  defp touched(before, wanted), do: for({f, v} <- wanted, v != before[f], do: f)

  defp upsert(draft, nil, rule_id, fields, actor) do
    Ash.create(
      DraftRule,
      Map.merge(fields, %{
        pipeline_id: draft.pipeline_id,
        request_draft_id: draft.id,
        rule_id: rule_id,
        changed_by: who(actor)
      }),
      actor: actor,
      tenant: draft.tenant_id
    )
  end

  defp upsert(_draft, row, _rule_id, fields, actor) do
    Ash.update(row, Map.put(fields, :changed_by, who(actor)),
      actor: actor,
      tenant: row.tenant_id
    )
  end

  defp saved(nil, _rule, %{was: was}, _draft),
    do: {:ok, %{rule: was, was: was, row: nil, conflicts: []}}

  defp saved(row, _rule, %{was: was}, draft), do: {:ok, entry(row, was, draft.tenant_id)}

  defp destroy(row, actor), do: Ash.destroy(row, actor: actor, tenant: row.tenant_id)

  # In one transaction with the draft's own `:rules_changed`, which locks the
  # request and refuses a closed one, as a save of the draft does.
  defp write(draft, what, actor, fun) do
    [RequestDraft, DraftRule]
    |> Ash.transact(fn ->
      with {:ok, _draft} <-
             Ash.update(draft, %{},
               action: :rules_changed,
               actor: actor,
               tenant: draft.tenant_id,
               context: Pipelines.in_transaction_context()
             ),
           do: bare(fun.())
    end)
    |> unwrapped()
    |> case do
      {:error, error} ->
        Logger.warning("#{what} draft #{draft.id} was refused: #{inspect(error)}")
        {:error, error}

      :ok ->
        AnnounceRequestDraft.changed(draft)
        :ok

      done ->
        AnnounceRequestDraft.changed(draft)
        {:ok, done}
    end
  end

  # `Ash.transact/2` wraps what it gets in `:ok` itself, and makes an error
  # class of an error: a text comes back out of it as it was.
  defp bare({:ok, value}), do: value
  defp bare(:ok), do: :ok
  defp bare({:error, text}) when is_binary(text), do: {:error, refused(text)}
  defp bare({:error, error}), do: {:error, error}

  defp refused(text),
    do: UnknownError.exception(error: text, vars: [refused: text])

  defp unwrapped({:ok, value}), do: value

  defp unwrapped({:error, %{errors: errors} = error}) when is_list(errors) do
    {:error, Enum.find_value(errors, error, &(is_map(&1) and (&1.vars || [])[:refused]))}
  end

  defp unwrapped({:error, %{vars: [refused: text]}}), do: {:error, text}
  defp unwrapped({:error, error}), do: {:error, error}

  # A change of a row by itself: a waiting one belongs to no draft any more.
  defp with_draft(%{request_draft_id: nil} = row, _actor, fun) do
    with {:error, error} <- fun.() do
      Logger.error("Alert rule change #{row.id} was not written: #{inspect(error)}")
      {:error, error}
    end
  end

  defp with_draft(row, actor, fun) do
    case Ash.get(RequestDraft, row.request_draft_id, tenant: row.tenant_id, authorize?: false) do
      {:ok, draft} ->
        write(draft, "Changing an alert rule in", actor, fun)

      {:error, error} ->
        Logger.warning("The draft of alert rule change #{row.id} was not read: #{inspect(error)}")
        {:error, "That draft is not there any more."}
    end
  end

  defp who(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp who(_actor), do: "Alternera"

  # ── going live ──────────────────────────────────────────────────────────

  @doc """
  The draft goes into its pipeline, saved as `revision`: its rows wait for
  that one, and those whose environment runs it already go live, in the
  caller's transaction, before the draft is destroyed. What waits keeps the
  request's title. Gives how many went live and how many wait. `read` is the
  `stamp/1` of the changes the person was asked about, nil for nobody asked.
  """
  @spec put_in(RequestDraft.t(), integer(), String.t() | nil, term()) ::
          {:ok, %{live: non_neg_integer(), waiting: non_neg_integer()}} | {:error, term()}
  def put_in(%RequestDraft{} = draft, revision, read, actor) do
    with {:ok, rows} <- rows(draft, actor),
         :ok <- as_read(rows, read),
         {:ok, [_ | _]} <- {:ok, rows},
         {:ok, now} <- standing(draft.tenant_id, draft.pipeline_id, SystemActor.new()),
         :ok <- agreed(rows, now),
         {:ok, %{intake: request}} <-
           Ash.load(draft, :intake, tenant: draft.tenant_id, authorize?: false),
         :ok <- wait(rows, %{revision: revision, request_title: request.title}, actor),
         :ok <- settle_served(draft.tenant_id, draft.pipeline_id, rows, actor),
         {:ok, waiting} <-
           waiting_rows(draft.tenant_id, [draft.pipeline_id], authorize?: false) do
      ids = MapSet.new(waiting, & &1.id)
      left = Enum.count(rows, &(&1.id in ids))
      {:ok, %{live: length(rows) - left, waiting: left}}
    else
      {:ok, []} -> {:ok, %{live: 0, waiting: 0}}
      {:error, error} -> {:error, error}
    end
  end

  defp as_read(_rows, nil), do: :ok

  defp as_read(rows, read) do
    if stamp(rows) == read,
      do: :ok,
      else: refuse("its alert rules were changed after you opened this. Look at them again first")
  end

  defp wait(rows, attrs, actor) do
    each_ok(rows, fn row ->
      Ash.update(row, attrs,
        action: :wait,
        actor: actor,
        tenant: row.tenant_id
      )
    end)
  end

  @impl true
  def check(tenant_id, selection, environment_id, actor) do
    release = %{environment_id: environment_id, selection: selection, before: nil}

    with {:ok, [_ | _] = rows} <-
           waiting_rows(tenant_id, Map.keys(selection), authorize?: false),
         {:ok, live} <- live(tenant_id),
         {:ok, [_ | _] = due} <- due_with(release, rows, live, tenant_id),
         :ok <- may(actor, due, tenant_id) do
      agreed(due, live)
    else
      {:ok, []} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def settle(tenant_id, release, actor) do
    settle_due(tenant_id, Map.keys(release.selection), actor, fn rows, live ->
      due_with(release, rows, live, tenant_id)
    end)
  end

  # What the environments run already of a pipeline: all of it, or what
  # changes the rules `only` changes.
  defp settle_served(tenant_id, pipeline_id, only \\ nil, actor) do
    settle_due(tenant_id, [to_string(pipeline_id)], actor, fn rows, live ->
      with {:ok, due} <- due(rows, live, tenant_id),
           do: {:ok, if(only, do: same_rules(due, only), else: due)}
    end)
  end

  defp settle_due(tenant_id, pipeline_ids, actor, pick) do
    with {:ok, [_ | _] = rows} <-
           waiting_rows(tenant_id, pipeline_ids, authorize?: false, lock: :for_update),
         {:ok, live} <- live(tenant_id),
         {:ok, [_ | _] = due} <- pick.(rows, live),
         :ok <- may(actor, due, tenant_id),
         :ok <- agreed(due, live) do
      each_ok(due, &make_live(&1, actor))
    else
      {:ok, []} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def committed(tenant_id) do
    with {:error, error} <- Live.changed(tenant_id) do
      Logger.error("Tenant #{tenant_id}'s alert rules were not announced: #{inspect(error)}")
      :ok
    end
  end

  @doc """
  Makes live what waits for `pipeline_id` though its environment runs the
  pipeline already: release control turned off since, or an environment that
  follows saves now.
  """
  @spec settle_now(String.t(), String.t(), term()) :: :ok | {:error, term()}
  def settle_now(tenant_id, pipeline_id, actor) do
    [OwnRule, DraftRule]
    |> Ash.transact(fn ->
      case settle_served(tenant_id, pipeline_id, actor) do
        {:error, {:goes_live, text}} -> {:error, refused(text)}
        done -> done
      end
    end)
    |> unwrapped()
    |> case do
      :ok ->
        committed(tenant_id)

      {:error, error} ->
        Logger.warning(
          "The alert rules that wait for pipeline #{pipeline_id} were not made live: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc "The waiting changes whose environment runs their pipeline's revision already."
  @spec overdue([DraftRule.t()], String.t()) :: {:ok, [DraftRule.t()]} | {:error, term()}
  def overdue([], _tenant_id), do: {:ok, []}

  def overdue(rows, tenant_id) do
    with {:ok, live} <- live(tenant_id), do: due(rows, live, tenant_id)
  end

  defp live(tenant_id) do
    case Settings.own_rules(tenant_id, SystemActor.new()) do
      {:ok, rules} -> {:ok, by_id(rules)}
      # Logged by `Settings`.
      {:error, _error} -> {:error, {:goes_live, "the alert rules could not be read; try again"}}
    end
  end

  # Those whose environment runs their pipeline's revision.
  defp due(rows, live, tenant_id) do
    with {:ok, columns} <- columns(tenant_id),
         do: {:ok, runs(rows, live, Map.new(columns, &{environment_id(&1), &1.items}))}
  end

  # Those a release makes due: what it serves in its environment, and in
  # those that follow the default one, that was not served there before
  # (`before`, nil while the release is not made live). A change left over
  # from before comes along only when it is of the same rule.
  defp due_with(release, rows, live, tenant_id) do
    with {:ok, columns} <- columns(tenant_id) do
      reached = Enum.filter(columns, &reached?(&1, release.environment_id))

      now = Map.new(reached, &{environment_id(&1), Map.merge(&1.items, release.selection)})
      before = Map.new(reached, &{environment_id(&1), release.before || &1.items})
      due = runs(rows, live, now)
      {:ok, same_rules(due, due -- runs(rows, live, before))}
    end
  end

  defp columns(tenant_id) do
    with :error <- EnvironmentReleases.overview(tenant_id),
         do: {:error, {:goes_live, "what the environments run could not be read; try again"}}
  end

  # One that serves no release of its own follows the default one.
  defp reached?(column, environment_id),
    do:
      environment_id(column) == environment_id or
        (is_nil(environment_id) and column.follows_default)

  defp same_rules(rows, others) do
    ids = MapSet.new(others, & &1.rule_id)
    Enum.filter(rows, &(&1.rule_id in ids))
  end

  defp runs(rows, live, served) do
    for {row, rule} <- in_order(rows, live),
        runs?(row, Map.get(served, watched(row, rule), %{})),
        do: row
  end

  # The environment a rule watches with the change. The rule's own may have
  # moved since the change was made.
  defp watched(%{kind: :add} = row, _rule), do: row.environment_id
  defp watched(%{fields: %{"environment_id" => id}}, _rule), do: id
  defp watched(_row, %{environment_id: id}), do: id
  defp watched(_row, nil), do: nil

  defp environment_id(%{key: :default}), do: nil
  defp environment_id(%{key: id}), do: id

  defp runs?(row, items) do
    case Map.get(items, to_string(row.pipeline_id)) do
      revision when is_integer(revision) -> revision >= row.revision
      _none -> false
    end
  end

  # A person who may change the rules themselves (`OwnRule`'s policy).
  defp may(actor, rows, tenant_id) do
    cond do
      conversation?(actor) ->
        refuse(
          "it would make live #{named(rows)}, changed in a request's draft. " <>
            "The assistant cannot do that: a tenant admin does it, in the app"
        )

      Map.get(actor || %{}, :system) == true ->
        refuse(
          "it would make live #{named(rows)}, changed in a request's draft. " <>
            "A tenant admin has to do that by hand"
        )

      admin?(actor, tenant_id) ->
        :ok

      true ->
        refuse(
          "it would make live #{named(rows)}, changed in a request's draft, " <>
            "and only a tenant admin may do that. Ask one of them to do this step"
        )
    end
  end

  @doc "Whether `actor` may make a draft's alert rules live: a tenant admin, never the assistant."
  @spec may_make_live?(term(), String.t()) :: boolean()
  def may_make_live?(actor, tenant_id),
    do:
      Map.get(actor || %{}, :system) != true and not conversation?(actor) and
        admin?(actor, tenant_id)

  defp conversation?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))

  # As `OwnRule`'s policy asks it: an enabled tenant admin's membership, and
  # a key that reaches as far.
  defp admin?(actor, tenant_id) do
    with {:ok, user_id} when is_binary(user_id) <- ActorRoles.user_id(actor),
         true <- ActorRoles.membership?(user_id, tenant_id, [:tenant_admin]) do
      is_nil(ActorRoles.api_key(actor)) or
        ActorRoles.one_of?(actor, tenant_id, [:tenant_admin])
    else
      _not_one -> false
    end
  end

  # `now`: the rules they are made on, by id.
  defp agreed(rows, now) do
    case for {row, rule} <- in_order(rows, now), conflicts(row, rule) != [], do: row do
      [] ->
        :ok

      rows ->
        refuse(
          "#{named(rows)} changed since the draft changed #{them(rows)}. " <>
            "Choose which holds on the Alerts tab first"
        )
    end
  end

  # As the person, so the rule's own policy is asked once more.
  defp make_live(%{kind: :add} = row, actor) do
    attrs = Map.merge(row.fields, %{"id" => row.rule_id, "created_by" => row.changed_by})
    opts = [action: :from_draft, actor: actor, tenant: row.tenant_id]

    with {:ok, _rule} <- Ash.create(OwnRule, attrs, opts),
         do: Ash.destroy(row, authorize?: false, tenant: row.tenant_id)
  end

  defp make_live(row, actor) do
    opts = [actor: actor, tenant: row.tenant_id]

    with {:ok, live} <- Settings.own_rule(row.tenant_id, actor, row.rule_id),
         :ok <- write_rule(row, live, opts),
         do: Ash.destroy(row, authorize?: false, tenant: row.tenant_id)
  end

  defp write_rule(%{kind: :remove}, nil, _opts), do: :ok
  defp write_rule(%{kind: :remove}, live, opts), do: Ash.destroy(live, opts)

  # Removed between the question (`agreed/2`) and this.
  defp write_rule(row, nil, _opts),
    do: refuse("the alert rule #{inspect(row.name)} was removed meanwhile")

  defp write_rule(%{kind: :change} = row, live, opts) do
    # The scope's fields hold together: a system given to a rule on all
    # traffic would move its scope (`OwnRule.on_its_system/2`).
    with {:ok, _rule} <- Ash.update(live, row.fields, opts), do: :ok
  end

  defp each_ok(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        done when done == :ok or elem(done, 0) == :ok ->
          {:cont, :ok}

        {:error, error} ->
          Logger.error(
            "Alert rule #{inspect(row.name)} (change #{row.id}) was not made live: #{inspect(error)}"
          )

          {:halt, {:error, readable(error, row)}}
      end
    end)
  end

  defp readable(%Forbidden{} = error, _row), do: error
  defp readable({:goes_live, _text} = refusal, _row), do: refusal

  defp readable(error, row),
    do:
      {:goes_live,
       "the alert rule #{inspect(row.name)} could not be written: #{Alternera.ErrorMessage.human(error)}"}

  defp refuse(text), do: {:error, {:goes_live, text}}

  defp named(rows) do
    case rows |> Enum.map(&inspect(&1.name)) |> Enum.uniq() do
      [name] ->
        "the alert rule " <> name

      names ->
        "the alert rules " <>
          Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)
    end
  end

  defp them([_row]), do: "it"
  defp them(_rows), do: "them"

  defp logged({:error, error} = result, what) do
    Logger.error("#{what} failed: #{inspect(error)}")
    result
  end

  defp logged(result, _what), do: result
end
