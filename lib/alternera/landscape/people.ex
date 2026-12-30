defmodule Alternera.Landscape.People do
  @moduledoc """
  The people records' operations (plan 072 phase 2), shared by the People
  pages, the system page, the MCP tools and the import: people and teams,
  and the part each one has in a system (`Landscape.SystemRole`).

  As in `Landscape.Systems`, every call runs as `actor` under the
  resources' policies, and a failed write is returned for the caller to
  log and show.

  ## Access

  What a person's login would show follows from their parts, never from a
  separate setting. `access/2` says which login a person has: `:admin` (a
  tenant admin, who builds for every system), `:member` (any other enabled
  membership) or `:none`. A person without a user has none.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.GuestLogins
  alias Alternera.Accounts.MemberName
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Landscape.ClientPart
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.PersonMail
  alias Alternera.Landscape.SystemRole
  alias Alternera.Repo
  alias Alternera.SystemActor

  @loads [:user, :stands_in, roles: [:external_system], client_parts: [:client]]

  @part_labels %{
    decides: "Decides",
    looks_after: "Looks after it",
    is_told: "Is told",
    outside_contact: "Outside contact"
  }

  @part_meanings %{
    decides: "Approves requests that touch it. Gets its open alerts.",
    looks_after: "Does the daily work in it. Gets its alerts and tasks.",
    is_told: "Gets a note when something about it changes. Is not asked.",
    outside_contact: "A supplier's or partner's contact. Reached by mail only."
  }

  @part_summaries %{
    decides: "one per system · says yes or no to changes · gets alerts",
    looks_after: "does the daily work in the system · gets alerts and tasks",
    is_told: "kept informed · never asked, never given tasks",
    outside_contact: "a supplier or partner · reached by mail only"
  }

  @doc "What a part is called on screen."
  @spec part_label(atom()) :: String.t()
  def part_label(part), do: Map.fetch!(@part_labels, part)

  @doc "What a part means for the person, one sentence."
  @spec part_meaning(atom()) :: String.t()
  def part_meaning(part), do: Map.fetch!(@part_meanings, part)

  @doc "The part's short description for the list of the four."
  @spec part_summary(atom()) :: String.t()
  def part_summary(part), do: Map.fetch!(@part_summaries, part)

  @doc "The tenant's people and teams, by name, with their parts and their systems."
  @spec list(String.t(), term()) :: {:ok, [Person.t()]} | {:error, term()}
  def list(tenant_id, actor) do
    Person
    |> Ash.Query.sort(name: :asc)
    |> Ash.Query.load(@loads)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  @doc "One person by id or by exact name; `{:ok, nil}` when there is none."
  @spec get(String.t(), term(), String.t()) :: {:ok, Person.t() | nil} | {:error, term()}
  def get(tenant_id, actor, id_or_name) when is_binary(id_or_name) do
    query =
      case byte_size(id_or_name) == 36 && Ecto.UUID.cast(id_or_name) do
        {:ok, id} -> Ash.Query.filter(Person, id == ^id)
        _name -> Ash.Query.filter(Person, name == ^id_or_name)
      end

    query
    |> Ash.Query.load(@loads)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "Creates a person or a team."
  @spec create(String.t(), term(), map()) :: {:ok, Person.t()} | {:error, term()}
  def create(tenant_id, actor, attrs) do
    with {:ok, person} <-
           Ash.create(Person, Map.take(attrs, Person.fields()), actor: actor, tenant: tenant_id) do
      Ash.load(person, @loads, actor: actor, tenant: tenant_id)
    end
  end

  @doc "Whether the actor may add people (a tenant admin)."
  @spec can_create?(String.t(), term()) :: boolean()
  def can_create?(tenant_id, actor) do
    # The membership check reads the record's tenant_id, which multitenancy
    # sets only when the action runs: set it here as it would be.
    Person
    |> Ash.Changeset.for_create(:create, %{}, actor: actor, tenant: tenant_id)
    |> Ash.Changeset.force_change_attribute(:tenant_id, tenant_id)
    |> Ash.can?(actor, maybe_is: false)
  end

  @doc "Changes a person's fields."
  @spec update(Person.t(), term(), map()) :: {:ok, Person.t()} | {:error, term()}
  def update(%Person{} = person, actor, attrs) do
    with {:ok, person} <-
           Ash.update(person, Map.take(attrs, Person.fields()),
             actor: actor,
             tenant: person.tenant_id
           ) do
      Ash.load(person, @loads, actor: actor, tenant: person.tenant_id)
    end
  end

  @doc """
  Sets what the person is sent by mail (`Person.mail_fields/0`), as a
  tenant admin or as the person themselves with their login (`:set_mail`).
  """
  @spec set_mail(Person.t(), term(), map()) :: {:ok, Person.t()} | {:error, term()}
  def set_mail(%Person{} = person, actor, attrs) do
    with {:ok, person} <-
           Ash.update(person, Map.take(attrs, Person.mail_fields()),
             action: :set_mail,
             actor: actor,
             tenant: person.tenant_id
           ) do
      Ash.load(person, @loads, actor: SystemActor.new(), tenant: person.tenant_id)
    end
  end

  @doc "Deletes a person and their parts in systems."
  @spec delete(Person.t(), term()) :: :ok | {:error, term()}
  def delete(%Person{} = person, actor),
    do: Ash.destroy(person, actor: actor, tenant: person.tenant_id)

  @doc """
  Gives `person` the `part` in `system`, changing the part they had there,
  or removes their part when `part` is `nil`. A second person who decides
  about the system is refused. A person with a login is mailed that their
  part changed, whatever they chose (`PersonMail.part_changed/3`).
  """
  @spec set_part(Person.t(), ExternalSystem.t(), term(), atom() | nil) ::
          {:ok, SystemRole.t() | nil} | {:error, term()}
  def set_part(%Person{} = person, %ExternalSystem{} = system, actor, part) do
    person |> write_part(system, actor, part) |> view_changed(person)
  end

  defp write_part(person, system, actor, part) do
    opts = [actor: actor, tenant: person.tenant_id]

    existing =
      SystemRole
      |> Ash.Query.filter(person_id == ^person.id and external_system_id == ^system.id)
      |> Ash.read_one(opts)

    with {:ok, role} <- existing,
         {:ok, _} = result <- write_part(role, person, system, part, opts) do
      if (role && role.part) != part, do: PersonMail.part_changed(person, system, part)
      result
    end
  end

  defp write_part(nil, _person, _system, nil, _opts), do: {:ok, nil}

  defp write_part(nil, person, system, part, opts) do
    Ash.create(
      SystemRole,
      %{person_id: person.id, external_system_id: system.id, part: part},
      opts
    )
  end

  defp write_part(role, _person, _system, nil, opts) do
    with :ok <- Ash.destroy(role, opts), do: {:ok, nil}
  end

  defp write_part(role, _person, _system, part, opts), do: Ash.update(role, %{part: part}, opts)

  @doc """
  Gives `person` the part "handles its keys" in `client`, or takes it away
  when `handles?` is false. No other part brings it along: it is given
  here alone.
  """
  @spec set_client_part(Person.t(), Alternera.Accounts.Client.t(), term(), boolean()) ::
          {:ok, ClientPart.t() | nil} | {:error, term()}
  def set_client_part(%Person{} = person, client, actor, handles?) do
    person |> write_client_part(client, actor, handles?) |> view_changed(person)
  end

  # A part given, changed or taken away changes what the person's guest
  # pages show: they are told (`GuestLogins.view_changed/2`) and read it
  # again, so a part taken away stops showing at once, not on the next
  # mount.
  defp view_changed({:ok, _} = done, person) do
    GuestLogins.view_changed(person.tenant_id, person.id)
    done
  end

  defp view_changed(error, _person), do: error

  defp write_client_part(person, client, actor, handles?) do
    opts = [actor: actor, tenant: person.tenant_id]

    existing =
      ClientPart
      |> Ash.Query.filter(person_id == ^person.id and client_id == ^client.id)
      |> Ash.read_one(opts)

    case {existing, handles?} do
      {{:error, error}, _} ->
        {:error, error}

      {{:ok, nil}, false} ->
        {:ok, nil}

      {{:ok, %ClientPart{} = part}, true} ->
        {:ok, part}

      {{:ok, nil}, true} ->
        Ash.create(ClientPart, %{person_id: person.id, client_id: client.id}, opts)

      {{:ok, part}, false} ->
        with :ok <- Ash.destroy(part, opts), do: {:ok, nil}
    end
  end

  @doc "The clients whose keys `person` handles, each part with its client."
  @spec client_parts(Person.t(), term()) :: {:ok, [ClientPart.t()]} | {:error, term()}
  def client_parts(%Person{} = person, actor) do
    ClientPart
    |> Ash.Query.filter(person_id == ^person.id)
    |> Ash.Query.load(:client)
    |> Ash.read(actor: actor, tenant: person.tenant_id)
  end

  @doc """
  A refusal as a sentence for a person: an identity's own message (one
  decider per system, one part per person and system, a name taken) on
  its own, without the field Ash names it under; anything else as
  `ErrorMessage.human/1` renders it.
  """
  @spec refusal(term()) :: String.t()
  def refusal(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.find_value(fn
      %Ash.Error.Changes.InvalidAttribute{message: message, value: nil}
      when is_binary(message) ->
        String.capitalize(message) <> "."

      _other ->
        nil
    end)
    |> Kernel.||(Alternera.ErrorMessage.human(error))
  end

  @doc "The parts in `system`, each with its person, decides first."
  @spec roles_of(ExternalSystem.t(), term()) :: {:ok, [SystemRole.t()]} | {:error, term()}
  def roles_of(%ExternalSystem{} = system, actor) do
    SystemRole
    |> Ash.Query.filter(external_system_id == ^system.id)
    |> Ash.Query.load(person: [:user])
    |> Ash.read(actor: actor, tenant: system.tenant_id)
    |> case do
      {:ok, roles} -> {:ok, Enum.sort_by(roles, &{part_order(&1.part), &1.person.name})}
      error -> error
    end
  end

  @doc "Who decides about each system of the tenant: `%{system_id => person}`."
  @spec deciders(String.t(), term()) :: {:ok, %{String.t() => Person.t()}} | {:error, term()}
  def deciders(tenant_id, actor) do
    SystemRole
    |> Ash.Query.filter(part == :decides)
    |> Ash.Query.load(:person)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, roles} -> {:ok, Map.new(roles, &{&1.external_system_id, &1.person})}
      error -> error
    end
  end

  defp part_order(part), do: Enum.find_index(SystemRole.parts(), &(&1 == part))

  @doc """
  The login each of `people` has in the tenant: `%{person_id => :admin |
  :member | :guest | :invited | :none}`, from one read of the memberships
  of their users and one of the tenant's guest logins
  (`Accounts.GuestLogins`): a guest has opened their invitation, an
  invited person has not yet.
  """
  @spec access(String.t(), [Person.t()]) :: %{
          String.t() => :admin | :member | :guest | :invited | :none
        }
  def access(tenant_id, people) do
    user_ids = people |> Enum.map(& &1.user_id) |> Enum.reject(&is_nil/1)

    roles =
      if user_ids == [] do
        %{}
      else
        UserTenantMembership
        |> Ash.Query.filter(
          tenant_id == ^tenant_id and user_id in ^user_ids and disabled == false
        )
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, memberships} ->
            Map.new(memberships, &{&1.user_id, &1.role})

          {:error, error} ->
            Logger.error(
              "People: failed to read the memberships of #{tenant_id}: #{inspect(error)}"
            )

            %{}
        end
      end

    guests = if user_ids == [], do: %{}, else: GuestLogins.by_person(tenant_id)

    Map.new(people, fn person ->
      {person.id, access_of(Map.get(roles, person.user_id), Map.get(guests, person.id))}
    end)
  end

  defp access_of(:tenant_admin, _login), do: :admin
  defp access_of(role, _login) when not is_nil(role), do: :member
  defp access_of(nil, %{opened_at: nil}), do: :invited
  defp access_of(nil, %{}), do: :guest
  defp access_of(nil, nil), do: :none

  @doc "Who changed a person last and when, or `nil`."
  @spec last_change(Person.t()) :: {String.t(), DateTime.t()} | nil
  def last_change(%Person{} = person) do
    Person.Version
    |> Ash.Query.filter(version_source_id == ^person.id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(:actor)
    |> Ash.read(authorize?: false, tenant: person.tenant_id)
    |> case do
      {:ok, [%{actor: %{} = user} = version]} ->
        {MemberName.shown(user), version.version_inserted_at}

      {:ok, _none} ->
        nil

      {:error, error} ->
        Logger.error("People: failed to read the versions of #{person.id}: #{inspect(error)}")
        nil
    end
  end

  @doc "Runs `fun` in a transaction, rolling back on `{:error, _}`."
  @spec transaction((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def transaction(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:ok, value} -> value
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end
end
