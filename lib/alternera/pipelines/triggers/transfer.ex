defmodule Alternera.Pipelines.Triggers.Transfer do
  @moduledoc """
  A pipeline's triggers as documents, and documents written back as
  triggers: what an export carries (`ExportImport.Exporter`), what an
  import writes (`ExportImport.Importer`) and what a release freezes and
  applies when it is activated (`Pipelines.Changes.ApplyRelease`).

  A document is a trigger's settings with its client by id and by
  display name (`as_client_name`), so a file moved to another tenant finds
  the user of the same name; the pipeline is the one the document sits
  under. The state (`Pipelines.TriggerState`) never travels.

  Written back, a trigger is matched by name in the pipeline's tenant. One
  that is created always arrives disabled, whatever the document says: two
  environments reading the same queue must not both start consuming because
  one imported the other's file. One that exists takes the document's
  settings and keeps its own `enabled`.

  Where a trigger runs travels by name: `runs_in_live` and
  `environments`, the names of its environments (`Triggers.Unit`). A
  created trigger takes them, each name that is an environment here (and
  none without the `environments` licence); one that exists keeps its own,
  as it keeps `enabled`: where a trigger runs is the machine's choice.

  Nothing here removes a trigger but `remove_unlisted/4`, which an import
  under Overwrite all calls for a pipeline whose document lists its
  triggers: the pipeline's triggers the list does not name are deleted.
  A name is a trigger's in the whole tenant, so `write/4` moves a trigger
  that another pipeline has to the pipeline it is written for; the
  importer therefore hands `remove_unlisted/4` and `unlisted/3` the
  triggers of every pipeline of the file, and one named anywhere in it is
  kept.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Licensing
  alias Alternera.Pipelines.Trigger
  alias Alternera.SystemActor
  alias Alternera.Testing.Environment

  # The settings a document carries, besides its client. Read at run
  # time: a module attribute would make this module depend on `Trigger` at
  # compile time, and `Releases` calls it.
  # Where it runs is carried apart, by environment name (`places/2`).
  defp settings,
    do:
      Trigger.writable_fields() --
        [:pipeline_id, :as_client_id, :runs_in_live, :environment_ids]

  @type document :: %{String.t() => term()}

  @type outcome ::
          {:created | :updated | :unchanged | :removed, String.t()}
          | {:failed, String.t(), String.t()}

  @doc """
  The triggers of each of `pipeline_ids` in `tenant_id` as documents,
  pipeline id => documents sorted by name. A pipeline without triggers has
  no key. `users` maps client ids to display names; without it they are
  read. A failed read is logged and gives none.
  """
  @spec documents([String.t()], String.t(), %{String.t() => String.t()} | nil) ::
          %{String.t() => [document()]}
  def documents(pipeline_ids, tenant_id, users \\ nil)

  def documents([], _tenant_id, _users), do: %{}

  def documents(pipeline_ids, tenant_id, users) when is_binary(tenant_id) do
    case read_documents(pipeline_ids, tenant_id, users) do
      {:ok, documents} -> documents
      :error -> %{}
    end
  end

  @doc """
  `documents/3` that tells no triggers (`{:ok, %{}}`) from a failed read
  (`:error`, logged): an export writes an empty `triggers` list for a
  pipeline without triggers, which an Overwrite all import reads as "this
  pipeline has none", and must not write it when they could not be read.
  """
  @spec read_documents([String.t()], String.t(), %{String.t() => String.t()} | nil) ::
          {:ok, %{String.t() => [document()]}} | :error
  def read_documents(pipeline_ids, tenant_id, users \\ nil)

  def read_documents([], _tenant_id, _users), do: {:ok, %{}}

  def read_documents(pipeline_ids, tenant_id, users) when is_binary(tenant_id) do
    ids = Enum.map(pipeline_ids, &to_string/1)

    Trigger
    |> Ash.Query.filter(tenant_id == ^tenant_id and pipeline_id in ^ids)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, []} ->
        {:ok, %{}}

      {:ok, triggers} ->
        users = users || user_names(tenant_id)
        names = environment_names(tenant_id)

        {:ok,
         triggers
         |> Enum.group_by(&to_string(&1.pipeline_id))
         |> Map.new(fn {id, list} -> {id, Enum.map(list, &document(&1, users, names))} end)}

      {:error, error} ->
        Logger.error("Failed to read the triggers of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  @doc """
  One trigger as a document, its client named from `users` (id =>
  name) and the environments it runs in from `environments` (id => name):
  `runs_in_live: false` when it does not run in Live, and `environments`,
  the names sorted, when it runs in any. A trigger that runs in Live only
  has neither, so its document is what it was before environments.
  """
  @spec document(Trigger.t(), %{String.t() => String.t()}, %{String.t() => String.t()}) ::
          document()
  def document(%Trigger{} = trigger, users, environments \\ %{}) do
    user_id = to_string(trigger.as_client_id)

    settings()
    |> Map.new(&{Atom.to_string(&1), plain(Map.get(trigger, &1))})
    |> Map.put("as_client_id", user_id)
    |> with_places(trigger, environments)
    |> then(fn doc ->
      case Map.get(users, user_id) do
        nil -> doc
        name -> Map.put(doc, "as_client_name", name)
      end
    end)
  end

  defp with_places(doc, trigger, environments) do
    names =
      (trigger.environment_ids || [])
      |> Enum.flat_map(&List.wrap(Map.get(environments, to_string(&1))))
      |> Enum.sort()

    doc
    |> then(&if(trigger.runs_in_live == false, do: Map.put(&1, "runs_in_live", false), else: &1))
    |> then(&if(names == [], do: &1, else: Map.put(&1, "environments", names)))
  end

  defp plain(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp plain(value), do: value

  @doc """
  Writes `documents` as triggers of `pipeline_id` in `tenant_id`, each
  matched by name, as `actor`. A document's client is its id when that
  is one of the tenant's clients, else the one client pipelines may act as with
  its `as_client_name`. A trigger that cannot be written is logged and
  answered `{:failed, name, message}`; the others are written all the same.
  """
  @spec write(String.t(), [document()], String.t(), term()) :: [outcome()]
  def write(pipeline_id, documents, tenant_id, actor) when is_list(documents) do
    users = users_for(documents, tenant_id)
    existing = existing(tenant_id)

    for %{"name" => name} = doc when is_binary(name) <- documents do
      case Map.get(existing, name) do
        nil -> create(pipeline_id, doc, tenant_id, users, actor)
        trigger -> update(trigger, pipeline_id, doc, tenant_id, users, actor)
      end
    end
  end

  @doc """
  The names of `pipeline_id`'s triggers in `tenant_id` that `documents`
  do not list, sorted: what `remove_unlisted/4` would delete. A failed
  read is logged and gives none.
  """
  @spec unlisted(String.t(), [document()], String.t()) :: [String.t()]
  def unlisted(pipeline_id, documents, tenant_id) when is_list(documents),
    do: pipeline_id |> unlisted_triggers(documents, tenant_id) |> Enum.map(& &1.name)

  @doc """
  Deletes the triggers of `pipeline_id` in `tenant_id` that `documents` do
  not list, by name, as `actor`: `{:removed, name}` for each, or
  `{:failed, name, message}` (logged) for one that could not be deleted.
  A trigger of another pipeline is never touched.
  """
  @spec remove_unlisted(String.t(), [document()], String.t(), term()) :: [outcome()]
  def remove_unlisted(pipeline_id, documents, tenant_id, actor) when is_list(documents) do
    for trigger <- unlisted_triggers(pipeline_id, documents, tenant_id) do
      case Ash.destroy(trigger, actor: actor, tenant: tenant_id) do
        :ok ->
          Logger.info(
            "Import: removed trigger '#{trigger.name}' of pipeline #{pipeline_id} in tenant " <>
              "#{tenant_id}: the file does not list it"
          )

          {:removed, trigger.name}

        {:error, error} ->
          message = message(error)

          Logger.error(
            "Failed to remove trigger '#{trigger.name}' of tenant #{tenant_id}: #{message}"
          )

          {:failed, trigger.name, message}
      end
    end
  end

  defp unlisted_triggers(pipeline_id, documents, tenant_id) do
    listed = for %{"name" => name} <- documents, into: MapSet.new(), do: name
    pipeline_id = to_string(pipeline_id)

    tenant_id
    |> existing()
    |> Map.values()
    |> Enum.filter(
      &(to_string(&1.pipeline_id) == pipeline_id and not MapSet.member?(listed, &1.name))
    )
    |> Enum.sort_by(& &1.name)
  end

  defp create(pipeline_id, doc, tenant_id, users, actor) do
    with {:ok, attrs} <- attributes(pipeline_id, doc, users) do
      Trigger
      |> Ash.Changeset.for_create(
        :create,
        attrs
        |> Map.merge(places(doc, tenant_id))
        |> Map.put(:tenant_id, tenant_id)
        |> Map.put(:enabled, false),
        actor: actor,
        tenant: tenant_id
      )
      |> Ash.create()
    end
    |> outcome(:created, doc["name"], tenant_id)
  end

  defp update(trigger, pipeline_id, doc, tenant_id, users, actor) do
    with :ok <- same_kind(trigger, doc),
         {:ok, attrs} <- attributes(pipeline_id, doc, users) do
      attrs = Map.delete(attrs, :enabled)

      if unchanged?(trigger, attrs) do
        {:ok, :unchanged}
      else
        trigger
        |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant_id)
        |> Ash.update()
      end
    end
    |> outcome(:updated, doc["name"], tenant_id)
  end

  # A trigger keeps its kind (`Trigger.kind/1`): a document of the other
  # kind is refused here, in words about the file, before the update would
  # be refused in words about an edit.
  defp same_kind(trigger, doc) do
    case clash(trigger, doc) do
      nil -> :ok
      clash -> {:error, clash_text([clash])}
    end
  end

  @doc """
  The triggers among `documents` (pipeline id => documents) of the
  pipelines in `pipeline_ids` whose name is taken in `tenant_id` by a
  trigger of the other kind (`Trigger.kind/1`), which a write would refuse:
  `%{name, existing, file}`, each kind an atom, sorted by name. A failed
  read is logged and gives none.
  """
  @spec kind_clashes(%{String.t() => [document()]}, [String.t()], String.t()) :: [map()]
  def kind_clashes(documents, pipeline_ids, tenant_id) do
    existing = existing(tenant_id)

    pipeline_ids
    |> Enum.flat_map(&Map.get(documents, to_string(&1), []))
    |> Enum.flat_map(fn
      %{"name" => name} = doc when is_map_key(existing, name) ->
        List.wrap(clash(Map.fetch!(existing, name), doc))

      _doc ->
        []
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp clash(trigger, doc) do
    file = doc |> Map.get("mode") |> doc_kind()

    if file && file != Trigger.kind(trigger.mode),
      do: %{name: trigger.name, existing: Trigger.kind(trigger.mode), file: file}
  end

  defp doc_kind(mode) when mode in ["source", :source], do: :source
  defp doc_kind(nil), do: nil
  defp doc_kind(mode) when is_binary(mode) or is_atom(mode), do: :schedule
  defp doc_kind(_mode), do: nil

  @doc "What `kind_clashes/3` found, in words."
  @spec clash_text([map()]) :: String.t()
  def clash_text(clashes) do
    Enum.map_join(clashes, "; ", fn %{name: name, existing: existing, file: file} ->
      "the trigger #{name} here is #{kind_words(existing)} and the file's is " <>
        "#{kind_words(file)}: a trigger keeps its kind, so rename or delete the one here"
    end)
  end

  defp kind_words(:schedule), do: "a schedule"
  defp kind_words(:source), do: "a source trigger"

  defp outcome({:ok, :unchanged}, _done, name, _tenant_id), do: {:unchanged, name}
  defp outcome({:ok, _trigger}, done, name, _tenant_id), do: {done, name}

  defp outcome({:error, error}, _done, name, tenant_id) do
    message = message(error)
    Logger.error("Failed to write trigger '#{name}' of tenant #{tenant_id}: #{message}")
    {:failed, name, message}
  end

  defp message(%{errors: [_ | _] = errors}), do: Enum.map_join(errors, "; ", &Exception.message/1)
  defp message(message) when is_binary(message), do: message
  defp message(error), do: inspect(error)

  defp unchanged?(trigger, attrs),
    do: Enum.all?(attrs, fn {key, value} -> plain(Map.get(trigger, key)) == plain(value) end)

  # The document's settings as attributes, a text value of an atom field
  # read as one of the field's values.
  defp attributes(pipeline_id, doc, users) do
    with {:ok, user_id} <- client(doc, users) do
      attrs =
        for field <- settings(), Map.has_key?(doc, Atom.to_string(field)), into: %{} do
          {field, Map.fetch!(doc, Atom.to_string(field))}
        end

      {:ok, attrs |> Map.put(:pipeline_id, pipeline_id) |> Map.put(:as_client_id, user_id)}
    end
  end

  defp client(doc, %{ids: ids, granted: granted}) do
    id = doc["as_client_id"]
    name = doc["as_client_name"]

    cond do
      is_binary(id) and MapSet.member?(ids, id) ->
        {:ok, id}

      match?([_], Map.get(granted, name)) ->
        {:ok, hd(Map.fetch!(granted, name))}

      is_binary(name) ->
        {:error, "no client named #{inspect(name)} that pipelines may act as"}

      true ->
        {:error, "its client is not in this tenant"}
    end
  end

  defp users_for(documents, tenant_id) do
    if documents == [] do
      %{ids: MapSet.new(), granted: %{}}
    else
      %{
        ids: tenant_id |> user_names() |> Map.keys() |> MapSet.new(),
        granted:
          tenant_id
          |> Client.granted_clients()
          |> Enum.group_by(& &1.display_name, &to_string(&1.id))
      }
    end
  end

  defp existing(tenant_id) do
    case Trigger.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
      {:ok, triggers} ->
        Map.new(triggers, &{&1.name, &1})

      {:error, error} ->
        Logger.error("Failed to read the triggers of tenant #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  # Where a created trigger runs: the document's Live flag, and its
  # environments by name among the tenant's (a name not here is left out).
  # Without the environments licence, Live's flag only.
  defp places(doc, tenant_id) do
    ids =
      if Licensing.feature_enabled?(:environments) do
        by_name = tenant_id |> environment_names() |> Map.new(fn {id, name} -> {name, id} end)

        doc
        |> Map.get("environments", [])
        |> List.wrap()
        |> Enum.flat_map(&List.wrap(by_name[&1]))
      else
        []
      end

    %{runs_in_live: Map.get(doc, "runs_in_live", true) != false, environment_ids: ids}
  end

  defp environment_names(tenant_id) do
    Environment
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, environments} ->
        Map.new(environments, &{to_string(&1.id), &1.name})

      {:error, error} ->
        Logger.error("Failed to read the environments of tenant #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  defp user_names(tenant_id) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :display_name])
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, users} ->
        Map.new(users, &{to_string(&1.id), &1.display_name})

      {:error, error} ->
        Logger.error("Failed to read the clients of tenant #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end
end
