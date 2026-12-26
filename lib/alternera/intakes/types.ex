defmodule Alternera.Intakes.Types do
  @moduledoc """
  Intake types and their versions (spec 071, FR-001 to FR-006), shared by
  the Intake screen's form builder, the MCP tools and the import.

  Every call runs as `actor` under the resources' policies: tenant admins
  write, every member reads. A save that changes the fields creates the
  next version and points the type at it, in one transaction; a save that
  changes only the name, key or description creates none. A failed write is
  returned, not logged: the caller shows it and logs it as its own error.

  `ensure_defaults/1` gives a tenant its copies of the shipped types
  (`Intakes.Defaults`) the first time its types are listed.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Defaults
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.IntakeType
  alias Alternera.Intakes.IntakeTypeVersion
  alias Alternera.Landscape.Systems
  alias Alternera.Repo

  @doc """
  The tenant's intake types by name, archived ones last when
  `include_archived: true` (default false). Copies of the shipped types are
  made first when the tenant has none yet.
  """
  @spec list(String.t(), term(), keyword()) :: {:ok, [IntakeType.t()]} | {:error, term()}
  def list(tenant_id, actor, opts \\ []) do
    _ = ensure_defaults(tenant_id)

    query =
      if Keyword.get(opts, :include_archived, false),
        do: IntakeType,
        else: Ash.Query.filter(IntakeType, is_nil(archived_at))

    query
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, types} -> {:ok, Enum.sort_by(types, &{not is_nil(&1.archived_at), &1.name})}
      other -> other
    end
  end

  @doc """
  One type by id or key, `{:ok, nil}` when there is none. A key not found
  is looked for again after the tenant's copies of the shipped types are
  made, so a request starts by a shipped type's key before anyone has
  listed the types.
  """
  @spec get(String.t(), term(), String.t()) :: {:ok, IntakeType.t() | nil} | {:error, term()}
  def get(tenant_id, actor, id_or_key) when is_binary(id_or_key) do
    # Only a 36-character text is an id: `Ecto.UUID.cast/1` also takes any
    # 16-byte binary as a raw id, which the key `new-api-consumer` is.
    case byte_size(id_or_key) == 36 && Ecto.UUID.cast(id_or_key) do
      {:ok, id} ->
        IntakeType
        |> Ash.Query.filter(id == ^id)
        |> Ash.read_one(actor: actor, tenant: tenant_id)

      _key ->
        with {:ok, nil} <- by_key(tenant_id, actor, id_or_key) do
          if ensure_defaults(tenant_id) > 0,
            do: by_key(tenant_id, actor, id_or_key),
            else: {:ok, nil}
        end
    end
  end

  defp by_key(tenant_id, actor, key) do
    IntakeType
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "A type's current version, `{:ok, nil}` before the first save."
  @spec current_version(IntakeType.t(), term()) ::
          {:ok, IntakeTypeVersion.t() | nil} | {:error, term()}
  def current_version(%IntakeType{current_version: 0}, _actor), do: {:ok, nil}

  def current_version(%IntakeType{id: id, current_version: number, tenant_id: tenant_id}, actor) do
    IntakeTypeVersion
    |> Ash.Query.filter(intake_type_id == ^id and number == ^number)
    |> Ash.Query.load(:author)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "Every version of a type, newest first."
  @spec versions(IntakeType.t(), term()) :: {:ok, [IntakeTypeVersion.t()]} | {:error, term()}
  def versions(%IntakeType{id: id, tenant_id: tenant_id}, actor) do
    IntakeTypeVersion
    |> Ash.Query.filter(intake_type_id == ^id)
    |> Ash.Query.sort(number: :desc)
    |> Ash.Query.load(:author)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  @doc """
  Creates a type with its first version: `attrs` (`:key`, `:name`,
  `:description`) and `fields` (`Intakes.Form`).
  """
  @spec create(String.t(), term(), map(), [map()], keyword()) ::
          {:ok, IntakeType.t()} | {:error, term()}
  def create(tenant_id, actor, attrs, fields, opts \\ []) do
    attrs = attrs |> take_attrs() |> Map.put(:default_key, opts[:default_key])

    transaction(fn ->
      with {:ok, type} <- Ash.create(IntakeType, attrs, actor: actor, tenant: tenant_id),
           {:ok, type, _version} <-
             add_version(type, actor, fields, opts[:note], opts[:decision_keys]) do
        type
      end
    end)
  end

  @doc """
  Saves a type: its name, key and description, and, when `fields` or
  `attrs[:decision_keys]` (the keys whose change asks the deciders for a
  fresh yes) differ from the current version's, a new version that new
  intakes use (FR-005). `{:ok, type, version_or_nil}`, the version only
  when one was made.
  """
  @spec save(IntakeType.t(), term(), map(), [map()] | nil, String.t() | nil) ::
          {:ok, IntakeType.t(), IntakeTypeVersion.t() | nil} | {:error, term()}
  def save(%IntakeType{} = type, actor, attrs, fields, note \\ nil) do
    transaction(fn ->
      with {:ok, type} <- update_attrs(type, actor, take_attrs(attrs)),
           {:ok, current} <- current_version(type, actor) do
        decides = decision_keys(attrs)
        fields = fields_to_save(fields, decides, current)

        if unchanged?(current, fields, decides) do
          {type, nil}
        else
          decides = decides || (current && current.decision_keys)

          case add_version(type, actor, fields, note, decides) do
            {:ok, type, version} -> {type, version}
            {:error, error} -> {:error, error}
          end
        end
      end
    end)
    |> case do
      {:ok, {type, version}} -> {:ok, type, version}
      {:error, error} -> {:error, error}
    end
  end

  # Only the keys that change the decision given: the current fields again.
  defp fields_to_save(nil, decides, %{fields: fields}) when is_list(decides), do: fields
  defp fields_to_save(fields, _decides, _current), do: fields

  # Nothing to save as a version: no fields given, or the same fields and
  # the same keys that change the decision as the current version.
  defp unchanged?(_current, nil, _decides), do: true
  defp unchanged?(nil, _fields, _decides), do: false

  defp unchanged?(current, fields, decides) do
    same_fields?(current.fields, fields) and
      (is_nil(decides) or Enum.sort(decides) == Enum.sort(current.decision_keys))
  end

  @doc "A copy of a type, with its current fields, under a new name and key."
  @spec copy(IntakeType.t(), term(), map()) :: {:ok, IntakeType.t()} | {:error, term()}
  def copy(%IntakeType{} = type, actor, attrs) do
    with {:ok, current} <- current_version(type, actor) do
      fields = if current, do: current.fields, else: []

      attrs = %{
        key: attrs[:key] || attrs["key"] || type.key <> "-copy",
        name: attrs[:name] || attrs["name"] || "Copy of " <> type.name,
        description: type.description
      }

      create(type.tenant_id, actor, attrs, fields,
        note: "Copied from #{type.name}",
        decision_keys: current && current.decision_keys
      )
    end
  end

  @doc "Archives a type: no new intakes; existing ones stay as they are (spec 071)."
  @spec archive(IntakeType.t(), term()) :: {:ok, IntakeType.t()} | {:error, term()}
  def archive(%IntakeType{} = type, actor),
    do: Ash.update(type, %{}, action: :archive, actor: actor, tenant: type.tenant_id)

  @doc "Makes an archived type usable again."
  @spec restore(IntakeType.t(), term()) :: {:ok, IntakeType.t()} | {:error, term()}
  def restore(%IntakeType{} = type, actor),
    do: Ash.update(type, %{}, action: :restore, actor: actor, tenant: type.tenant_id)

  @doc """
  Gives the tenant a copy of each shipped type it has no copy of yet
  (`Intakes.Defaults`), as the system actor: the shipped types are
  "available to every tenant", whoever opens Intake first. A key the tenant
  already uses for a type of its own gets a `-2` suffix. Returns how many
  were made; a failure is logged and the rest go on.
  """
  @spec ensure_defaults(String.t() | nil) :: non_neg_integer()
  def ensure_defaults(nil), do: 0

  def ensure_defaults(tenant_id) do
    system = Alternera.SystemActor.new()

    IntakeType
    |> Ash.Query.select([:id, :key, :default_key])
    |> Ash.read(actor: system, tenant: tenant_id)
    |> case do
      {:ok, existing} ->
        have = MapSet.new(existing, & &1.default_key)
        keys = MapSet.new(existing, & &1.key)

        Defaults.all()
        |> Enum.reject(&MapSet.member?(have, &1.default_key))
        |> Enum.count(fn default ->
          key = free_key(default.key, keys)
          attrs = %{key: key, name: default.name, description: default.description}

          case create(tenant_id, system, attrs, default.fields,
                 default_key: default.default_key,
                 note: "Shipped with the product"
               ) do
            {:ok, _type} ->
              true

            {:error, error} ->
              # A concurrent first open made the same copy: the identity on
              # (tenant, default_key) refuses the second, which is fine.
              Logger.warning(
                "Intake: could not copy the shipped type #{default.default_key} " <>
                  "for tenant #{tenant_id}: #{inspect(error)}"
              )

              false
          end
        end)

      {:error, error} ->
        Logger.error("Intake: failed to read the intake types of #{tenant_id}: #{inspect(error)}")
        0
    end
  end

  @doc "A key for a type called `name`: lower case, words joined by `-`."
  @spec suggest_key(String.t() | nil) :: String.t()
  def suggest_key(name) do
    case Systems.suggest_key(name) do
      "system" -> "intake"
      key -> key
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────

  defp add_version(type, actor, fields, note, decision_keys) do
    attrs =
      %{
        intake_type_id: type.id,
        number: type.current_version + 1,
        fields: fields,
        note: note
      }
      |> then(&if(decision_keys, do: Map.put(&1, :decision_keys, decision_keys), else: &1))

    with {:ok, version} <-
           Ash.create(IntakeTypeVersion, attrs, actor: actor, tenant: type.tenant_id),
         {:ok, type} <-
           Ash.update(type, %{current_version: version.number},
             action: :set_current_version,
             actor: actor,
             tenant: type.tenant_id
           ) do
      {:ok, type, version}
    end
  end

  defp update_attrs(type, _actor, attrs) when map_size(attrs) == 0, do: {:ok, type}

  defp update_attrs(type, actor, attrs),
    do: Ash.update(type, attrs, actor: actor, tenant: type.tenant_id)

  defp same_fields?(stored, fields) do
    case Form.normalize(fields) do
      {:ok, cleaned} -> cleaned == stored
      {:error, _} -> false
    end
  end

  defp decision_keys(attrs) do
    case attrs[:decision_keys] || attrs["decision_keys"] do
      keys when is_list(keys) -> keys |> Enum.map(&to_string/1) |> Enum.uniq()
      _ -> nil
    end
  end

  defp take_attrs(attrs) do
    attrs
    |> Enum.flat_map(fn
      {key, value} when key in [:key, :name, :description] -> [{key, value}]
      {"key", value} -> [{:key, value}]
      {"name", value} -> [{:name, value}]
      {"description", value} -> [{:description, value}]
      _ -> []
    end)
    |> Map.new()
  end

  defp free_key(key, keys) do
    if MapSet.member?(keys, key),
      do: Enum.find(Stream.map(2..1000, &"#{key}-#{&1}"), &(not MapSet.member?(keys, &1))),
      else: key
  end

  defp transaction(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:error, error} -> Repo.rollback(error)
        result -> result
      end
    end)
  end
end
