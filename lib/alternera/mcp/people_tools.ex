defmodule Alternera.Mcp.PeopleTools do
  @moduledoc """
  MCP tools for the people records (plan 072 phase 2): the people and teams
  a tenant's integrations concern and the part each has in a system
  (decides, looks after it, is told, outside contact).

  Each tool runs as the key's user under the records' own policies
  (`Landscape.Person`, `SystemRole`), through `Landscape.People` as the
  People pages do: every role reads, a tenant admin writes a person, and a
  tenant admin or a developer a person's part in a system.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.ErrorMessage
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.SystemRole
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure

  @clearable [
    :title,
    :description,
    :organisation,
    :email,
    :phone,
    :hours,
    :what_they_decide,
    :how_to_work_with,
    :good_to_know
  ]

  @parts_doc "decides, looks_after, is_told or outside_contact"

  json_api do
    type "person-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/people/:person/details", :get_person
      route :post, "/people", :create_person
      route :patch, "/people/:person", :update_person
      route :delete, "/people/:person", :delete_person
      route :post, "/people/:person/parts", :set_person_part
    end
  end

  actions do
    action :list_people, :map do
      description "List the tenant's people and teams with their parts in systems."

      run fn _input, context ->
        with_context(context, "list_people", fn tenant_id, actor ->
          case People.list(tenant_id, actor) do
            {:ok, people} ->
              access = People.access(tenant_id, people)

              {:ok,
               %{people: Enum.map(people, &format(&1, access, actor)), count: length(people)}}

            {:error, error} ->
              failed("list people", error)
          end
        end)
      end
    end

    action :get_person, :map do
      description "A person or team by id or exact name: their record, parts and access."

      argument :person, :string do
        description "Id or exact name"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "get_person", fn tenant_id, actor ->
          case fetch(tenant_id, actor, input.arguments.person) do
            {:ok, person} -> {:ok, format(person, People.access(tenant_id, [person]), actor)}
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the person", error)
          end
        end)
      end
    end

    action :create_person, :map do
      description "Add a person or a team."

      argument :name, :string do
        description "Name, unique in the tenant"
        allow_nil? false
      end

      argument :kind, :atom do
        description "person or team"
        constraints one_of: Person.kinds()
      end

      argument :title, :string, description: "What they do"
      argument :description, :string, description: "One sentence about them"
      argument :outside, :boolean, description: "Outside the company (a supplier or partner)"
      argument :organisation, :string, description: "Department, or the outside company"
      argument :email, :string, description: "Mail address"
      argument :phone, :string, description: "Phone"
      argument :hours, :string, description: "When they can be reached"
      argument :what_they_decide, :string, description: "Prose: what they decide"
      argument :how_to_work_with, :string, description: "Prose: how to work with them"
      argument :good_to_know, :string, description: "Prose: good to know"

      run fn input, context ->
        with_context(context, "create_person", fn tenant_id, actor ->
          attrs =
            input.arguments
            |> Map.take(Person.fields())
            |> Map.reject(fn {_key, value} -> is_nil(value) end)

          case People.create(tenant_id, actor, attrs) do
            {:ok, person} -> {:ok, format(person, People.access(tenant_id, [person]), actor)}
            {:error, error} -> failed("add the person", error)
          end
        end)
      end
    end

    action :update_person, :map do
      description "Change a person or team; omitted fields stay, an empty text clears."

      argument :person, :string do
        description "Id or exact name"
        allow_nil? false
      end

      argument :name, :string, description: "Name"

      argument :kind, :atom do
        description "person or team"
        constraints one_of: Person.kinds()
      end

      argument :title, :string, description: "What they do"
      argument :description, :string, description: "One sentence about them"
      argument :outside, :boolean, description: "Outside the company"
      argument :organisation, :string, description: "Department, or the outside company"
      argument :email, :string, description: "Mail address"
      argument :phone, :string, description: "Phone"
      argument :hours, :string, description: "When they can be reached"
      argument :away_from, :date, description: "First day away"
      argument :away_until, :date, description: "Last day away"
      argument :what_they_decide, :string, description: "Prose: what they decide"
      argument :how_to_work_with, :string, description: "Prose: how to work with them"
      argument :good_to_know, :string, description: "Prose: good to know"

      run fn input, context ->
        with_context(context, "update_person", fn tenant_id, actor ->
          args = input.arguments

          attrs =
            args
            |> Map.take(Person.fields())
            |> Map.filter(fn {key, value} ->
              not is_nil(value) or (key in @clearable and Map.has_key?(args, key))
            end)
            |> Map.new(fn {key, value} ->
              if key in @clearable and value == "", do: {key, nil}, else: {key, value}
            end)

          with {:ok, person} <- fetch(tenant_id, actor, args.person),
               {:ok, updated} <- People.update(person, actor, attrs) do
            {:ok, format(updated, People.access(tenant_id, [updated]), actor)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("update the person", error)
          end
        end)
      end
    end

    action :delete_person, :map do
      description "Delete a person or team and their parts in systems."

      argument :person, :string do
        description "Id or exact name"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "delete_person", fn tenant_id, actor ->
          with {:ok, person} <- fetch(tenant_id, actor, input.arguments.person),
               :ok <- People.delete(person, actor) do
            {:ok, %{deleted: true, person_id: person.id, name: person.name}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("delete the person", error)
          end
        end)
      end
    end

    action :set_person_part, :map do
      description "Give a person a part in a system, change it, or remove it (part none)."

      argument :person, :string do
        description "Id or exact name"
        allow_nil? false
      end

      argument :system, :string do
        description "System id or key"
        allow_nil? false
      end

      argument :part, :string do
        description @parts_doc <> ", or none to remove"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "set_person_part", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, part} <- part(args.part),
               {:ok, person} <- fetch(tenant_id, actor, args.person),
               {:ok, system} <- fetch_system(tenant_id, actor, args.system),
               {:ok, _role} <- People.set_part(person, system, actor, part),
               {:ok, person} <- fetch(tenant_id, actor, person.id) do
            {:ok, format(person, People.access(tenant_id, [person]), actor)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("set the part", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_people, :get_person]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:create_person, :update_person, :delete_person]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # A person's part in a system is the system's record (`SystemRole`),
    # which a developer writes as the rest of a system.
    policy action(:set_person_part) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp failed(what, error) do
    ErrorLog.log(what, error)
    {:error, "Failed to #{what}: #{ErrorMessage.detailed(error)}"}
  end

  defp part("none"), do: {:ok, nil}

  defp part(text) do
    case Enum.find(SystemRole.parts(), &(Atom.to_string(&1) == text)) do
      nil -> {:error, "Unknown part #{inspect(text)}: use " <> @parts_doc <> " or none"}
      part -> {:ok, part}
    end
  end

  defp fetch(tenant_id, actor, id_or_name) do
    case People.get(tenant_id, actor, id_or_name) do
      {:ok, nil} -> {:error, "Person not found: #{id_or_name}"}
      other -> other
    end
  end

  defp fetch_system(tenant_id, actor, id_or_key) do
    case Systems.get(tenant_id, actor, id_or_key) do
      {:ok, nil} -> {:error, "System not found: #{id_or_key}"}
      other -> other
    end
  end

  # The login by name; a tenant admin sees the address of one without.
  defp format(person, access, actor) do
    person
    |> Map.take([:id | Person.fields()] ++ [:inserted_at, :updated_at])
    |> Map.drop([:stands_in_id, :user_id])
    |> Map.put(:stands_in, person.stands_in && person.stands_in.name)
    |> Map.put(
      :login,
      person.user &&
        MemberName.shown(person.user, MemberName.may_see_addresses?(actor, person.tenant_id))
    )
    |> Map.put(:access, Map.get(access, person.id, :none))
    |> Map.put(
      :parts,
      Enum.map(person.roles, fn role ->
        %{
          system: role.external_system.key,
          system_name: role.external_system.name,
          part: role.part
        }
      end)
    )
  end
end
