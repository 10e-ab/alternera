defmodule Alternera.Intakes.Submissions do
  @moduledoc """
  Intakes (spec 071, FR-007 to FR-014): start, save, submit, move along
  the flow, assign, link, list and read, shared by the Intake screen, the
  MCP tools, the assistant and the import.

  Every call runs as `actor` under `Intake`'s policies, so the screen and
  the tools cannot differ in what they allow. A failed write is returned,
  not logged: the caller shows it and logs it as its own error.

  ## Search and filters

  `list/3` filters in the database: status, type, requester and assignee by
  column; the referenced system by `system_ids @> ARRAY[id]` (GIN index);
  the search by `search_text LIKE '%term%'` on the lower-cased title and
  answers (trigram index); whose (Work's Mine and Waiting for me) and the
  desired date (the `desired_date` answer, an ISO date) by expression. Both derived columns are written with the
  answers (`Changes.DeriveAnswers`), so a list of thousands of intakes
  reads no answers documents to filter. The list is newest first and capped
  (`@list_limit`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Accounts.User
  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Validations.EstimateToAccept
  alias Alternera.Intakes.Versions

  @list_limit 500

  @doc """
  The tenant's intakes, newest first, filtered by `filters` (all optional):
  `:status` (or `"open"`: not yet built or declined, or built and changed
  since; or a list of statuses, any of which matches), `:intake_type_id`,
  `:requester_id`, `:assignee_id` (`"none"` for unassigned), `:system_id`,
  `:spec_id` (the spec the request changes), `:search`, `:whose`,
  `:wanted`, `:limit`.

  `:whose` is `{:mine, user_id, can_build}` (asked for or built by the
  user, and, for a tenant admin or a developer, who may take one, the
  submitted ones nobody builds) or `{:waiting, user_id, can_build}` (what
  waits for the user: their drafts, and what they build that is submitted,
  approved or built and changed since). `:wanted` is `{"overdue" | "week" | "month" |
  "none", today}`: before today and still open, in today and the 6 or 29
  days after, or no date.

  `count/3` counts what `list/3` would read with the same filters, uncapped.
  """
  @spec list(String.t(), term(), map()) :: {:ok, [Intake.t()]} | {:error, term()}
  def list(tenant_id, actor, filters \\ %{}) do
    limit = min(filters[:limit] || @list_limit, @list_limit)

    filters
    |> query()
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.Query.deselect([:search_text])
    |> Ash.Query.load([:intake_type, :requester, :assignee])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, intakes} -> {:ok, name_people(intakes, tenant_id)}
      {:error, error} -> {:error, error}
    end
  end

  # Only a tenant admin reads the other members' accounts, so to anyone else
  # a requester or a builder loads as nil, which reads as nobody. Every role
  # may see the name (`MemberName`): such a one gets it, and nothing more.
  defp name_people(intakes, tenant_id) do
    if Enum.any?(intakes, &(unread?(&1, :requester) or unread?(&1, :assignee))) do
      names = Map.new(members(tenant_id), &{&1.id, &1.name})
      Enum.map(intakes, &(&1 |> name_person(:requester, names) |> name_person(:assignee, names)))
    else
      intakes
    end
  end

  @doc """
  `intakes` with the history of those being built or built, for what a list
  says of them (`sent_back/1`, `Checks.same_person?/2`). A failed read is
  logged and leaves them as they are.
  """
  @spec with_moves([Intake.t()], term(), String.t()) :: [Intake.t()]
  def with_moves(intakes, actor, tenant_id) do
    moved = Enum.filter(intakes, &(&1.status in [:in_progress, :built]))

    case Ash.load(moved, [:events], actor: actor, tenant: tenant_id) do
      {:ok, moved} ->
        by_id = Map.new(moved, &{&1.id, &1.events})
        Enum.map(intakes, &%{&1 | events: Map.get(by_id, &1.id, &1.events)})

      {:error, error} ->
        Logger.error("Requests: failed to read the history of a list: #{inspect(error)}")
        intakes
    end
  end

  # The same for one request, with who did what in its history.
  defp name_all(intake, tenant_id) do
    [intake] = name_people([intake], tenant_id)

    if Enum.any?(intake.events, &unread?(&1, :actor)) do
      names = Map.new(members(tenant_id), &{&1.id, &1.name})
      Map.update!(intake, :events, fn all -> Enum.map(all, &name_person(&1, :actor, names)) end)
    else
      intake
    end
  end

  @ids %{requester: :requester_id, assignee: :assignee_id, actor: :actor_id}

  defp unread?(record, key),
    do: is_nil(Map.fetch!(record, key)) and Map.fetch!(record, @ids[key]) != nil

  defp name_person(record, key, names) do
    if unread?(record, key) do
      id = Map.fetch!(record, @ids[key])
      Map.put(record, key, %User{id: id, name: names[id]})
    else
      record
    end
  end

  @doc "How many intakes `list/3` would read with `filters`, without its cap."
  @spec count(String.t(), term(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count(tenant_id, actor, filters \\ %{}),
    do: filters |> query() |> Ash.count(actor: actor, tenant: tenant_id)

  defp query(filters) do
    Intake
    |> filter_by(:status, filters[:status])
    |> filter_by(:intake_type_id, filters[:intake_type_id])
    |> filter_by(:requester_id, filters[:requester_id])
    |> filter_by(:assignee_id, filters[:assignee_id])
    |> filter_by(:system_id, filters[:system_id])
    |> filter_by(:spec_id, filters[:spec_id])
    |> filter_by(:search, filters[:search])
    |> filter_by(:whose, filters[:whose])
    |> filter_by(:wanted, filters[:wanted])
  end

  defp filter_by(query, _key, nil), do: query
  defp filter_by(query, _key, ""), do: query

  defp filter_by(query, :status, "open"),
    do:
      Ash.Query.filter(
        query,
        status in [:draft, :submitted, :approved, :in_progress] or
          (status == :built and (is_nil(built_version) or version > built_version))
      )

  defp filter_by(query, :status, statuses) when is_list(statuses) do
    statuses = statuses |> Enum.map(&Flow.parse/1) |> Enum.reject(&is_nil/1)
    Ash.Query.filter(query, status in ^statuses)
  end

  defp filter_by(query, :status, status) do
    case Flow.parse(status) do
      nil -> Ash.Query.filter(query, false)
      status -> Ash.Query.filter(query, status == ^status)
    end
  end

  defp filter_by(query, :assignee_id, "none"), do: Ash.Query.filter(query, is_nil(assignee_id))

  defp filter_by(query, key, id)
       when key in [:intake_type_id, :requester_id, :assignee_id, :system_id, :spec_id] do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> filter_id(query, key, id)
      :error -> Ash.Query.filter(query, false)
    end
  end

  defp filter_by(query, :search, text) do
    case String.trim(text) do
      "" -> query
      term -> Ash.Query.filter(query, fragment("? LIKE ?", search_text, ^like_pattern(term)))
    end
  end

  defp filter_by(query, :whose, {:mine, user_id, true}),
    do:
      Ash.Query.filter(
        query,
        requester_id == ^user_id or assignee_id == ^user_id or
          (is_nil(assignee_id) and status == :submitted)
      )

  defp filter_by(query, :whose, {:mine, user_id, false}),
    do: Ash.Query.filter(query, requester_id == ^user_id or assignee_id == ^user_id)

  # The builder is the assignee, or a tenant admin or a developer while
  # nobody is.
  defp filter_by(query, :whose, {:waiting, user_id, true}),
    do:
      Ash.Query.filter(
        query,
        (status == :draft and requester_id == ^user_id) or
          ((assignee_id == ^user_id or is_nil(assignee_id)) and
             (status in [:submitted, :approved] or
                (status == :built and (is_nil(built_version) or version > built_version))))
      )

  defp filter_by(query, :whose, {:waiting, user_id, false}),
    do:
      Ash.Query.filter(
        query,
        (status == :draft and requester_id == ^user_id) or
          (assignee_id == ^user_id and
             (status in [:submitted, :approved] or
                (status == :built and (is_nil(built_version) or version > built_version))))
      )

  # The desired date is an ISO date answer; anything else counts as none.
  defp filter_by(query, :wanted, {"none", _today}),
    do:
      Ash.Query.filter(
        query,
        fragment(
          "NOT coalesce((?->>'desired_date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}', false)",
          answers
        )
      )

  defp filter_by(query, :wanted, {"overdue", %Date{} = today}) do
    query
    |> filter_by(:status, "open")
    |> desired_between(nil, Date.to_iso8601(today))
  end

  defp filter_by(query, :wanted, {"week", %Date{} = today}),
    do: desired_between(query, Date.to_iso8601(today), Date.to_iso8601(Date.add(today, 7)))

  defp filter_by(query, :wanted, {"month", %Date{} = today}),
    do: desired_between(query, Date.to_iso8601(today), Date.to_iso8601(Date.add(today, 30)))

  defp filter_by(query, :wanted, _any_time), do: query

  defp filter_id(query, :intake_type_id, id), do: Ash.Query.filter(query, intake_type_id == ^id)
  defp filter_id(query, :requester_id, id), do: Ash.Query.filter(query, requester_id == ^id)
  defp filter_id(query, :assignee_id, id), do: Ash.Query.filter(query, assignee_id == ^id)
  defp filter_id(query, :spec_id, id), do: Ash.Query.filter(query, spec_id == ^id)

  defp filter_id(query, :system_id, id),
    do: Ash.Query.filter(query, fragment("? @> ARRAY[?]::uuid[]", system_ids, type(^id, :uuid)))

  # A desired date from `from` (inclusive) to `until` (exclusive); ISO
  # dates and timestamps compare as text.
  defp desired_between(query, from, until) do
    query =
      Ash.Query.filter(
        query,
        fragment(
          "coalesce((?->>'desired_date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}', false)",
          answers
        ) and fragment("(?->>'desired_date') < ?", answers, ^until)
      )

    if from,
      do: Ash.Query.filter(query, fragment("(?->>'desired_date') >= ?", answers, ^from)),
      else: query
  end

  defp like_pattern(term) do
    escaped =
      term
      |> String.downcase()
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    "%" <> escaped <> "%"
  end

  @doc "The intakes whose system fields name `system_id` (a system's page, FR-013)."
  @spec for_system(String.t(), term(), String.t()) :: {:ok, [Intake.t()]} | {:error, term()}
  def for_system(tenant_id, actor, system_id), do: list(tenant_id, actor, %{system_id: system_id})

  @doc """
  The intakes linked to an object (`kind`, `target_id`): what its own screen
  lists (FR-013). Newest link first.
  """
  @spec linked_to(String.t(), term(), atom(), String.t()) ::
          {:ok, [Intake.t()]} | {:error, term()}
  def linked_to(tenant_id, actor, kind, target_id) do
    with {:ok, id} <- cast_uuid(target_id),
         {:ok, links} <-
           IntakeLink
           |> Ash.Query.filter(kind == ^kind and target_id == ^id)
           |> Ash.Query.sort(inserted_at: :desc)
           |> Ash.Query.load(intake: [:intake_type])
           |> Ash.read(actor: actor, tenant: tenant_id) do
      {:ok, links |> Enum.map(& &1.intake) |> Enum.reject(&is_nil/1) |> Enum.uniq_by(& &1.id)}
    end
  end

  @doc """
  One intake with its type, version, requester, assignee, the spec it
  changes (nil when it names none), history and links;
  `{:ok, nil}` when there is none.
  """
  @spec get(String.t(), term(), String.t()) :: {:ok, Intake.t() | nil} | {:error, term()}
  def get(tenant_id, actor, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Intake
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.load([
          :intake_type,
          :intake_type_version,
          :requester,
          :assignee,
          :spec,
          events: [:actor],
          links: [:created_by]
        ])
        |> Ash.read_one(actor: actor, tenant: tenant_id)
        |> case do
          {:ok, %Intake{} = intake} -> {:ok, name_all(intake, tenant_id)}
          other -> other
        end

      :error ->
        {:ok, nil}
    end
  end

  @doc """
  Starts a draft of type `intake_type_id` as `actor`, with optional first
  answers. `spec_id: id` names the spec the request changes: it then
  starts with that spec's systems, flows and data rows
  (`Changes.CopyFromSpec`). `source_text:` keeps the text it starts from.
  """
  @spec start(String.t(), term(), String.t(), String.t(), map(), keyword()) ::
          {:ok, Intake.t()} | {:error, term()}
  def start(tenant_id, actor, intake_type_id, title, answers \\ %{}, opts \\ []) do
    attrs =
      opts
      |> Keyword.take([:spec_id, :source_text])
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()
      |> Map.merge(%{intake_type_id: intake_type_id, title: title, answers: answers})

    Ash.create(Intake, attrs, action: :start, actor: actor, tenant: tenant_id)
  end

  @doc """
  Saves the title and answers of a draft, before its first submit (after
  it, a change is a version: `Intakes.Versions`). `expected_updated_at` (the `updated_at` the editor read)
  refuses the save when someone saved since.
  """
  @spec save(Intake.t(), term(), map(), DateTime.t() | nil) ::
          {:ok, Intake.t()} | {:error, term()}
  def save(%Intake{} = intake, actor, attrs, expected_updated_at \\ nil) do
    Ash.update(intake, write_attrs(intake, attrs, expected_updated_at),
      action: :edit,
      actor: actor,
      tenant: intake.tenant_id
    )
  end

  @doc """
  Submits a draft with the given title and answers; the first submit makes
  version 1. Refused with
  `{:error, {:invalid_answers, %{key => message}}}` when a required field is
  empty or a limit is broken, before anything is written, so a form marks
  the fields; the same check runs in the action.
  """
  @spec submit(Intake.t(), term(), map(), DateTime.t() | nil, String.t() | nil) ::
          {:ok, Intake.t()} | {:error, term()}
  def submit(
        %Intake{} = intake,
        actor,
        attrs,
        expected_updated_at \\ nil,
        note \\ nil,
        context \\ %{}
      ) do
    with {:ok, version} <- version(intake),
         answers = Answers.cast(version.fields, Map.get(attrs, :answers, intake.answers)),
         {:ok, _} <- precheck(version.fields, answers) do
      params =
        intake
        |> write_attrs(Map.put(attrs, :answers, answers), expected_updated_at)
        |> Map.put(:note, note)

      Ash.update(intake, params,
        action: :submit,
        actor: actor,
        tenant: intake.tenant_id,
        context: context
      )
    end
  end

  defp precheck(fields, answers) do
    case Answers.validate(fields, answers) do
      {:ok, answers} -> {:ok, answers}
      {:error, errors} -> {:error, {:invalid_answers, errors}}
    end
  end

  @doc "The version an intake was filled in against."
  def version(%Intake{intake_type_version: %{fields: _} = version}), do: {:ok, version}

  def version(%Intake{} = intake) do
    Ash.get(Alternera.Intakes.IntakeTypeVersion, intake.intake_type_version_id,
      authorize?: false,
      tenant: intake.tenant_id
    )
  end

  @doc """
  The builder's work on a request (plan 072 phase 5): `section_checks` (section =>
  %{"state" => "checked" | "asked", "by", "at", "question"}), `flows`,
  `estimate` (%{"agent", "people", "until"}), `decisions`, `yeses` and
  `yes_waived`. A tenant admin, a developer or the request's builder.
  """
  @spec plan(Intake.t(), term(), map()) :: {:ok, Intake.t()} | {:error, term()}
  def plan(%Intake{} = intake, actor, attrs),
    do: Ash.update(intake, attrs, action: :plan, actor: actor, tenant: intake.tenant_id)

  @doc """
  The requester (or a tenant admin) says that what was built works as
  asked (`:confirm`): only while the request is built.
  """
  @spec confirm(Intake.t(), term()) :: {:ok, Intake.t()} | {:error, term()}
  def confirm(%Intake{} = intake, actor),
    do: Ash.update(intake, %{}, action: :confirm, actor: actor, tenant: intake.tenant_id)

  @doc """
  The requester (or a tenant admin) says that what was built does not work:
  back to in progress, with `comment` in the history (`:send_back`). The page
  calls `Conversations.Threads.send_back/3`, which also writes it in the
  conversation.
  """
  @spec send_back(Intake.t(), term(), String.t()) :: {:ok, Intake.t()} | {:error, term()}
  def send_back(%Intake{} = intake, actor, comment),
    do:
      Ash.update(intake, %{comment: comment},
        action: :send_back,
        actor: actor,
        tenant: intake.tenant_id
      )

  @doc """
  Why a request in progress is being built again: the move that sent it back
  (its `note`, `actor`, `inserted_at` and `details["sent_back"]`), or nil when
  the building was started any other way.
  """
  @spec sent_back(Intake.t()) :: map() | nil
  def sent_back(%Intake{status: :in_progress, events: events}) when is_list(events) do
    events
    |> Enum.filter(&(&1.kind == :status and &1.to_status == :in_progress))
    |> Enum.max_by(& &1.inserted_at, DateTime, fn -> nil end)
    |> case do
      %{details: %{"sent_back" => _build}} = event -> event
      _started -> nil
    end
  end

  def sent_back(_intake), do: nil

  @doc "Whether `actor` may confirm the request now: its requester or a tenant admin, once built."
  @spec may_confirm?(Intake.t(), term()) :: boolean()
  def may_confirm?(%Intake{status: :built} = intake, actor),
    do: Ash.can?({intake, :confirm}, actor, tenant: intake.tenant_id)

  def may_confirm?(_intake, _actor), do: false

  @doc """
  The confirmation of what the request was last built as (`confirmed`
  whose `"version"` is its `built_version`), or nil: one given for an
  earlier build no longer counts.
  """
  @spec confirmed(Intake.t()) :: map() | nil
  def confirmed(%Intake{
        status: :built,
        built_version: version,
        confirmed: %{"version" => version} = word
      })
      when is_integer(version),
      do: word

  def confirmed(_intake), do: nil

  @doc """
  The requester (or a tenant admin) accepts the builder's estimate
  (`:accept_estimate`): only when one is given, before the build is done.
  """
  @spec accept_estimate(Intake.t(), term()) :: {:ok, Intake.t()} | {:error, term()}
  def accept_estimate(%Intake{} = intake, actor),
    do: Ash.update(intake, %{}, action: :accept_estimate, actor: actor, tenant: intake.tenant_id)

  @doc "Whether `actor` may accept the request's estimate now: its requester or a tenant admin, while there is one to accept."
  @spec may_accept_estimate?(Intake.t(), term()) :: boolean()
  def may_accept_estimate?(%Intake{} = intake, actor) do
    intake.status in EstimateToAccept.statuses() and
      Estimate.given?(intake.estimate) and
      Ash.can?({intake, :accept_estimate}, actor, tenant: intake.tenant_id)
  end

  @doc """
  The acceptance of the estimate as it stands (`estimate_accepted` whose
  `"estimate"` is what the request's estimate says), or nil: one given
  for an estimate that changed since no longer counts.
  """
  @spec estimate_accepted(map()) :: map() | nil
  def estimate_accepted(%{
        estimate_accepted: %{"estimate" => accepted} = word,
        estimate: estimate
      }) do
    values = Estimate.values(estimate)
    if values != %{} and values == accepted, do: word
  end

  def estimate_accepted(_intake), do: nil

  @doc "Moves an intake to `to` with an optional note (a tenant admin or a developer)."
  @spec transition(Intake.t(), term(), atom(), String.t() | nil) ::
          {:ok, Intake.t()} | {:error, term()}
  def transition(%Intake{} = intake, actor, to, note \\ nil, context \\ %{}) do
    Ash.update(intake, %{to: to, note: note},
      action: :transition,
      actor: actor,
      tenant: intake.tenant_id,
      context: context
    )
  end

  @doc """
  Assigns the builder, or unassigns with nil (a tenant admin or a
  developer). The action takes only someone who may build in the tenant
  (`Validations.MayBuild`).
  """
  @spec assign(Intake.t(), term(), String.t() | nil) :: {:ok, Intake.t()} | {:error, term()}
  def assign(%Intake{} = intake, actor, assignee_id) do
    assignee_id = if assignee_id in ["", "none"], do: nil, else: assignee_id

    Ash.update(intake, %{assignee_id: assignee_id},
      action: :assign,
      actor: actor,
      tenant: intake.tenant_id
    )
  end

  @doc """
  The tenant's members with an enabled membership, for the assignee picker
  and the requester filter: `[%{id:, name:, role:}]` by name. A member
  without a name goes by their address where `viewer` may see it, else by
  `MemberName.shown/1`. The role is for the server's own checks, not to show.
  """
  @spec members(String.t(), term()) :: [map()]
  def members(tenant_id, viewer \\ nil) do
    addresses? = MemberName.may_see_addresses?(viewer, tenant_id)

    Alternera.Accounts.UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id and disabled == false)
    |> Ash.Query.load(:user)
    |> Ash.read(actor: Alternera.SystemActor.new(), authorize?: false)
    |> case do
      {:ok, memberships} ->
        memberships
        |> Enum.reject(&is_nil(&1.user))
        |> Enum.map(
          &%{id: &1.user.id, name: MemberName.shown(&1.user, addresses?), role: &1.role}
        )
        |> Enum.sort_by(&String.downcase(&1.name))

      {:error, error} ->
        require Logger
        Logger.error("Intake: failed to read the members of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  @doc "How a user is named on an intake: never by their address (`MemberName`)."
  def user_name(nil), do: "—"
  def user_name(user), do: MemberName.shown(user)

  @doc "Deletes an intake (its requester's draft, or any as a tenant admin or a developer)."
  @spec delete(Intake.t(), term()) :: :ok | {:error, term()}
  def delete(%Intake{} = intake, actor),
    do: Ash.destroy(intake, actor: actor, tenant: intake.tenant_id)

  @doc """
  Links an object of `kind` (`IntakeLink.kinds/0`) to the intake, keeping its
  current name. `via: :assistant` when the assistant made it.
  """
  @spec link(Intake.t(), term(), atom(), String.t(), keyword()) ::
          {:ok, IntakeLink.t()} | {:error, term()}
  def link(%Intake{} = intake, actor, kind, target_id, opts \\ []) do
    with {:ok, id} <- cast_uuid(target_id),
         :ok <- not_self(intake, kind, id),
         {:ok, name} <- Links.name(intake.tenant_id, kind, id),
         {:ok, name} <- present(name, kind) do
      Ash.create(
        IntakeLink,
        %{
          intake_id: intake.id,
          kind: kind,
          target_id: id,
          target_name: name,
          via: opts[:via] || :manual,
          built_version: if((intake.version || 0) >= 1, do: intake.version)
        },
        actor: actor,
        tenant: intake.tenant_id
      )
    end
  end

  defp not_self(%{id: id}, :intake, id), do: {:error, "an intake cannot link to itself"}
  defp not_self(_intake, _kind, _id), do: :ok

  defp present(nil, kind),
    do: {:error, "no #{Links.kind_label(kind) |> String.downcase()} of the tenant has that id"}

  defp present(name, _kind), do: {:ok, name}

  @doc """
  Marks a linked object as built against `version` of its request (the
  builder brought it up to it). The request's open task to bring what was
  built up to a version is done once every linked object is at it.
  """
  @spec built_against(IntakeLink.t(), Intake.t(), term(), pos_integer()) ::
          {:ok, IntakeLink.t()} | {:error, term()}
  def built_against(%IntakeLink{} = link, %Intake{} = intake, actor, version) do
    with {:ok, link} <-
           Ash.update(link, %{built_version: version},
             action: :built_against,
             actor: actor,
             tenant: link.tenant_id
           ) do
      Versions.close_built_tasks(intake)
      {:ok, link}
    end
  end

  @doc "Removes a link (a tenant admin or a developer); the object itself is untouched."
  @spec unlink(IntakeLink.t(), term()) :: :ok | {:error, term()}
  def unlink(%IntakeLink{} = link, actor),
    do: Ash.destroy(link, actor: actor, tenant: link.tenant_id)

  @doc """
  The links of a loaded intake with whether their object still exists and
  its name today: `[%{link:, exists?:, name:}]`.
  """
  @spec resolve_links(Intake.t()) :: [map()]
  def resolve_links(%Intake{links: links, tenant_id: tenant_id}) when is_list(links) do
    current =
      links
      |> Enum.group_by(& &1.kind, & &1.target_id)
      |> Map.new(fn {kind, ids} ->
        case Links.names(tenant_id, kind, ids) do
          {:ok, names} -> {kind, names}
          {:error, _} -> {kind, :unknown}
        end
      end)

    Enum.map(links, fn link ->
      case Map.get(current, link.kind) do
        :unknown ->
          %{link: link, exists?: true, name: link.target_name}

        names ->
          %{
            link: link,
            exists?: Map.has_key?(names, link.target_id),
            name: Map.get(names, link.target_id, link.target_name)
          }
      end
    end)
  end

  @doc """
  Which reference answers point at records that are gone: `%{key => true}`
  for each system, environment, pipeline or API definition answer whose
  record the tenant no longer has (shown as removed, spec 071 edge cases).
  """
  @spec removed_references([map()], map(), String.t()) :: %{String.t() => true}
  def removed_references(fields, answers, tenant_id) do
    refs =
      for %{"type" => type, "key" => key} <- fields,
          type in Form.reference_types(),
          %{"id" => id} <- [Map.get(answers, key)],
          do: {type, key, id}

    refs
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn {type, refs} ->
      case Links.names(tenant_id, type, Enum.map(refs, &elem(&1, 2))) do
        {:ok, names} -> for {_t, key, id} <- refs, not Map.has_key?(names, id), do: {key, true}
        {:error, _} -> []
      end
    end)
    |> Map.new()
  end

  @doc """
  The per-field messages of a refused submit or save: `%{key => message}`,
  from `{:invalid_answers, map}` or the action's errors on `answers`.
  """
  @spec field_errors(term()) :: %{String.t() => String.t()}
  def field_errors({:invalid_answers, errors}), do: errors

  def field_errors(%{errors: errors}) when is_list(errors) do
    for %{field: :answers, path: [key | _]} = error <- errors, into: %{} do
      {to_string(key), Map.get(error, :message) || "is not valid"}
    end
  end

  def field_errors(_error), do: %{}

  @doc "Whether a refused write was refused because the intake changed meanwhile."
  @spec stale?(term()) :: boolean()
  def stale?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &(Map.get(&1, :field) == :expected_updated_at))

  def stale?(_error), do: false

  defp write_attrs(intake, attrs, expected_updated_at) do
    attrs
    |> Map.take([:description, :systems, :flows, :data_rows, :answer_sources, :estimate_wanted])
    |> Map.merge(%{
      title: Map.get(attrs, :title, intake.title),
      answers: Map.get(attrs, :answers, intake.answers),
      expected_updated_at: expected_updated_at
    })
  end

  defp cast_uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "#{inspect(id)} is not an id"}
    end
  end
end
