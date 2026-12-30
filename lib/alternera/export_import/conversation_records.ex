defmodule Alternera.ExportImport.ConversationRecords do
  @moduledoc """
  The conversation and documents of requests, systems and people (plan
  072 phase 4) in an export, format version 23: each message under
  `messages/<id>.yaml`, each document under `files/<id>.yaml`, written
  only when the export carries the requests (`requests: true`), since a
  conversation is a record of what happened, as a request is.

  What a message or file is on travels by name: a request by its id with
  its type key, title and submission time, a system by its key, a person
  by their name; a message's sender in People by name, a user by email
  (named again only when a member of the target tenant has that email).
  An uploaded file's bytes travel as base64.

  The import runs after the requests, systems and people. It finds the
  request by its id, or else by its type, title and submission time (what
  an imported request keeps), the system by key and the person by name; a
  message or file whose subject is in neither the tenant nor the file is
  refused with that reason. A comment on a task is not here: it travels
  with its task (`ExportImport.WorkRecords`). Every write runs as the
  system actor through the resources' `:import` and `:import_update`
  actions. An imported message gets a new id: `message_ids/3` gives the
  tenant's message for each message of the file, with which the requests'
  answer sources and their revisions' sources are pointed at the messages
  here (`IntakeRecords.link_messages/6`).

  A message or file the tenant already has is found by its id, else by
  its subject, author, creation time and text (a file: its name), else by
  its subject and creation time alone when exactly one has them (one
  whose text or name changed since it was imported). Under Create only it
  is left as it is. Under the other two modes it is rewritten from the
  file when it differs: a message's kind, author, subject, text, times,
  copy and suggestions; a file's kind, name, media type, bytes, text,
  author and the message it is attached to. One only the tenant has is
  left alone in every mode.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Conversations.Changes.NormalizeSuggestions
  alias Alternera.Conversations.Document
  alias Alternera.Conversations.Message
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.ImportedBy
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Ash.Resource.Info

  @groups [:conversation_messages, :conversation_files]
  @empty_group %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}

  @doc "The groups, in the order an import writes them; each is its archive directory."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The archive entry name of a document, without directory or extension."
  @spec entry_name(atom(), map()) :: String.t()
  def entry_name(_group, doc), do: to_string(doc["id"])

  # ---- Export ------------------------------------------------------------------

  @doc """
  `{:ok, %{conversation_messages: [doc], conversation_files: [doc]}}` of the tenant, read as the
  system actor, or `{:error, message}` (logged).

  `only: %{requests: ids, systems: ids, people: ids}` (the Export page's
  ticked records) keeps the messages and files on those: a request's, a
  system's own (on no request) and a person's own (on neither).
  """
  @spec export(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    only = Keyword.get(opts, :only)

    with {:ok, messages} <- read(Message, tenant_id, false, only),
         # A comment on a task travels with its task (`WorkRecords`), which
         # the import writes after the conversations.
         messages = Enum.filter(messages, &is_nil(&1.task_id)),
         {:ok, documents} <- read(Document, tenant_id, true, only),
         {:ok, subjects} <- subjects(tenant_id) do
      emails =
        emails(
          Enum.map(messages, & &1.author_user_id) ++ Enum.map(documents, & &1.author_user_id)
        )

      {:ok,
       %{
         conversation_messages:
           messages |> Enum.map(&message_doc(&1, subjects, emails)) |> Enum.sort_by(& &1["id"]),
         conversation_files:
           documents |> Enum.map(&file_doc(&1, subjects, emails)) |> Enum.sort_by(& &1["id"])
       }}
    end
  end

  # `with_data`: every attribute, the file bytes too (not selected by default).
  defp read(resource, tenant_id, with_data, only) do
    query =
      if with_data,
        do:
          Ash.Query.select(
            resource,
            resource |> Info.attribute_names() |> Enum.to_list()
          ),
        else: Ash.Query.new(resource)

    query
    |> only(only)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Export: failed to read #{inspect(resource)} of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the conversations could not be read"}
    end
  end

  # What is on one of the picked records: a request's, a system's own and
  # a person's own, as `on_doc/2` reads what a message or file is on.
  defp only(query, nil), do: query

  defp only(query, only) do
    requests = Map.get(only, :requests, [])
    systems = Map.get(only, :systems, [])
    people = Map.get(only, :people, [])

    Ash.Query.filter(
      query,
      intake_id in ^requests or
        (is_nil(intake_id) and system_id in ^systems) or
        (is_nil(intake_id) and is_nil(system_id) and person_id in ^people)
    )
  end

  defp subjects(tenant_id) do
    with {:ok, requests} <- read_subjects(Intake, tenant_id, load: [intake_type: [:key]]),
         {:ok, systems} <- read_subjects(ExternalSystem, tenant_id, []),
         {:ok, people} <- read_subjects(Person, tenant_id, []) do
      {:ok,
       %{
         requests:
           Map.new(requests, fn intake ->
             {intake.id,
              %{
                "id" => intake.id,
                "type" => intake.intake_type.key,
                "title" => intake.title,
                "submitted_at" => time(intake.submitted_at)
              }}
           end),
         systems: Map.new(systems, &{&1.id, &1.key}),
         people: Map.new(people, &{&1.id, &1.name})
       }}
    end
  end

  defp read_subjects(resource, tenant_id, opts) do
    resource
    |> Ash.Query.load(Keyword.get(opts, :load, []))
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Conversations: failed to read #{inspect(resource)} of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the records conversations are on could not be read"}
    end
  end

  defp emails(ids) do
    case ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :email])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, to_string(&1.email)})

          {:error, error} ->
            Logger.error("Export: failed to read the authors of conversations: #{inspect(error)}")
            %{}
        end
    end
  end

  defp on_doc(record, subjects) do
    cond do
      record.intake_id -> %{"request" => Map.get(subjects.requests, record.intake_id)}
      record.system_id -> %{"system" => Map.get(subjects.systems, record.system_id)}
      record.person_id -> %{"person" => Map.get(subjects.people, record.person_id)}
    end
  end

  defp message_doc(message, subjects, emails) do
    compact(%{
      "id" => message.id,
      "on" => on_doc(message, subjects),
      "kind" => to_string(message.kind),
      "author" => message.author_name,
      "author_person" => Map.get(subjects.people, message.author_person_id),
      "author_user" => Map.get(emails, message.author_user_id),
      "subject" => message.subject,
      "body" => message.body,
      "said_at" => time(message.said_at),
      "forwarded_by" => message.forwarded_by,
      "recorded_by" => message.recorded_by,
      "copy_sent_to" => message.copy_sent_to,
      "copy_sent_at" => message.copy_sent_at && DateTime.to_iso8601(message.copy_sent_at),
      "suggestions" => message.suggestions,
      "added" => time(message.inserted_at)
    })
  end

  defp file_doc(document, subjects, emails) do
    compact(%{
      "id" => document.id,
      "on" => on_doc(document, subjects),
      "kind" => to_string(document.kind),
      "name" => document.name,
      "media_type" => document.media_type,
      "data" => document.data && Base.encode64(document.data),
      "body" => document.body,
      "generated_from" => document.generated_from,
      "author" => document.author_name,
      "author_user" => Map.get(emails, document.author_user_id),
      "drafted" => document.drafted,
      "message" => document.message_id,
      "added" => time(document.inserted_at)
    })
  end

  defp time(nil), do: nil
  defp time(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp compact(doc), do: doc |> Enum.reject(fn {_k, v} -> v in [nil, [], false] end) |> Map.new()

  # ---- Preview -----------------------------------------------------------------

  @doc """
  What importing `messages` and `files` would do: `{summary, changes,
  errors}`, the summary `%{conversation_messages: %{create, update,
  skip}, conversation_files: …}`.
  A subject the import is about to create (a request, system or person in
  the same file) counts as found.

  `opts`: `:mode` (default `:create_only`) and `:requests`, the tenant's
  request for each request of the file (`IntakeRecords.request_ids/2`),
  and `:actor`, who imports (`ImportedBy`).
  """
  @spec preview([map()], [map()], String.t(), map(), keyword()) ::
          {map(), [map()], [String.t()]}
  def preview(messages, files, tenant_id, file, opts \\ [])
  def preview([], [], _tenant_id, _file, _opts), do: {%{}, [], []}

  def preview(messages, files, tenant_id, file, opts) do
    mode = Keyword.get(opts, :mode, :create_only)

    case targets(tenant_id, opts) do
      {:ok, targets} ->
        targets = add_file_subjects(targets, file)
        message_plan = Enum.map(messages, &{&1, plan(&1, targets, Message, mode, %{})})

        # A file attached to a message the tenant has names it by its id here.
        ids =
          for {doc, plan} <- message_plan, id = planned_id(plan), into: %{}, do: {doc["id"], id}

        file_plan = Enum.map(files, &{&1, plan(&1, targets, Document, mode, ids)})

        changes =
          for {doc, plan} <- message_plan ++ file_plan,
              action = elem(plan, 0),
              action in [:create, :update] do
            %{
              resource_type: if(Map.has_key?(doc, "name"), do: "file", else: "message"),
              name: label(doc),
              action: action,
              diff: %{},
              errors: []
            }
          end

        left_alone = fn plan, what ->
          plan
          |> Enum.count(&match?({_doc, {:skipped, _id}}, &1))
          |> ImportedBy.left_alone(what)
        end

        errors =
          for(
            {doc, {:refused, reason}} <- message_plan ++ file_plan,
            do: "#{name(doc)}: #{reason}"
          ) ++ left_alone.(message_plan, "messages") ++ left_alone.(file_plan, "files")

        {%{conversation_messages: count(message_plan), conversation_files: count(file_plan)},
         changes, errors}

      {:error, message} ->
        {%{}, [], [message]}
    end
  end

  defp planned_id({action, id}) when action in [:unchanged, :skipped], do: id
  defp planned_id({:update, record, _subject}), do: record.id
  defp planned_id(_plan), do: nil

  defp count(plan) do
    %{
      create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
      update: Enum.count(plan, &match?({_, {:update, _, _}}, &1)),
      skip:
        Enum.count(
          plan,
          &match?({_, {action, _}} when action in [:unchanged, :skipped, :refused], &1)
        )
    }
  end

  defp name(%{"name" => _} = doc), do: "file #{label(doc)}"
  defp name(doc), do: "message #{label(doc)}"

  # What follows the kind, which a preview's change states beside it.
  defp label(%{"name" => name}), do: name
  defp label(doc), do: "from #{doc["author"] || "someone"} (#{doc["said_at"]})"

  # Subjects the same file brings: they will exist when the import reaches
  # the conversations. One the tenant already has keeps its id.
  defp add_file_subjects(targets, file) do
    %{
      targets
      | request_keys:
          Enum.reduce(Map.get(file, :requests, []), targets.request_keys, fn doc, acc ->
            Map.put_new(acc, {doc["type"], doc["title"], doc["submitted_at"]}, :in_file)
          end),
        systems:
          Enum.reduce(
            Map.get(file, :systems, []),
            targets.systems,
            &Map.put_new(&2, &1["key"], :in_file)
          ),
        people:
          Enum.reduce(
            Map.get(file, :people, []),
            targets.people,
            &Map.put_new(&2, &1["name"], :in_file)
          )
    }
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's messages, then its files, into `tenant_id`, counting
  into `results` under `:conversation_messages` and `:conversation_files`.
  Runs as the system actor, as far as the importer (`opts[:actor]`) may
  (`ImportedBy`). `opts` as `preview/5`.
  """
  @spec apply(map(), [map()], [map()], String.t(), keyword()) :: map()
  def apply(results, messages, files, tenant_id, opts \\ [])
  def apply(results, [], [], _tenant_id, _opts), do: results

  def apply(results, messages, files, tenant_id, opts) do
    results = Map.merge(Map.new(@groups, &{&1, @empty_group}), results)
    mode = Keyword.get(opts, :mode, :create_only)

    case targets(tenant_id, opts) do
      {:ok, targets} ->
        {results, ids} =
          write_all(results, :conversation_messages, messages, targets, %{}, tenant_id, mode)

        {results, _ids} =
          write_all(results, :conversation_files, files, targets, ids, tenant_id, mode)

        results

      {:error, message} ->
        results
        |> fail_all(:conversation_messages, messages, message)
        |> fail_all(:conversation_files, files, message)
    end
  end

  @doc """
  The tenant's message for each message of the file, by the id it has in
  the file: `%{file id => id here}`, found as the import finds it (see
  the module documentation). Read after `apply/5`, it holds the messages
  the import created too. `opts` as `preview/5`. Empty when the tenant
  could not be read (logged).
  """
  @spec message_ids([map()], String.t(), keyword()) :: %{String.t() => String.t()}
  def message_ids(messages, tenant_id, opts \\ [])
  def message_ids([], _tenant_id, _opts), do: %{}

  def message_ids(messages, tenant_id, opts) do
    case targets(tenant_id, opts) do
      {:ok, targets} ->
        for %{"id" => id} = doc <- messages,
            is_binary(id),
            {:ok, subject} <- [resolve(doc["on"], targets)],
            stored = find(doc, subject, targets, Message),
            into: %{},
            do: {id, stored.id}

      {:error, _logged} ->
        %{}
    end
  end

  defp write_all(results, group, docs, targets, ids, tenant_id, mode) do
    resource = if group == :conversation_messages, do: Message, else: Document

    Enum.reduce(docs, {results, ids}, fn doc, {acc, ids} ->
      case plan(doc, targets, resource, mode, ids) do
        {:create, subject} ->
          case create(resource, doc, subject, targets, ids, tenant_id) do
            {:ok, record} ->
              {update_in(acc, [group, :created], &(&1 + 1)), Map.put(ids, doc["id"], record.id)}

            {:error, error} ->
              Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
              {refuse(acc, group, name(doc), ErrorMessage.human(error)), ids}
          end

        {:update, stored, _subject} ->
          ids = Map.put(ids, doc["id"], stored.id)

          case update(resource, stored, doc, targets, ids, tenant_id) do
            {:ok, _record} ->
              {update_in(acc, [group, :updated], &(&1 + 1)), ids}

            {:error, error} ->
              Logger.error("Import: could not update #{name(doc)}: #{inspect(error)}")
              {refuse(acc, group, name(doc), ErrorMessage.human(error)), ids}
          end

        {kept, id} when kept in [:unchanged, :skipped] ->
          log_kept(kept, doc)
          {update_in(acc, [group, kept], &(&1 + 1)), Map.put(ids, doc["id"], id)}

        {:refused, reason} ->
          {refuse(acc, group, name(doc), reason), ids}
      end
    end)
  end

  defp log_kept(:unchanged, _doc), do: :ok

  defp log_kept(:skipped, doc),
    do: Logger.warning("Import: #{name(doc)} left as it is: the importer is no tenant admin")

  defp refuse(results, group, name, reason) do
    results
    |> update_in([group, :failed], &(&1 + 1))
    |> update_in([group, :errors], &(&1 ++ ["#{name}: #{reason}"]))
  end

  defp fail_all(results, _group, [], _message), do: results

  defp fail_all(results, group, docs, message) do
    results
    |> update_in([group, :failed], &(&1 + length(docs)))
    |> update_in([group, :errors], &(&1 ++ [message]))
  end

  defp create(Message, doc, subject, targets, _ids, tenant_id) do
    Ash.create(
      Message,
      subject_attrs(subject)
      |> Map.merge(doc |> message_attrs(targets) |> ImportedBy.message(targets.by))
      |> Map.put(:inserted_at, parse_time(doc["added"]))
      |> Map.reject(fn {_k, v} -> is_nil(v) end),
      action: :import,
      actor: Alternera.SystemActor.new(),
      tenant: tenant_id
    )
  end

  defp create(Document, doc, subject, targets, ids, tenant_id) do
    with {:ok, attrs} <- file_attrs(doc, targets, ids) do
      Ash.create(
        Document,
        subject_attrs(subject)
        |> Map.merge(ImportedBy.file(attrs, targets.by))
        |> Map.put(:inserted_at, parse_time(doc["added"]))
        |> Map.reject(fn {_k, v} -> is_nil(v) end),
        action: :import,
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
    end
  end

  # A message or file the tenant has, rewritten from the file: a field the
  # file leaves out is cleared, as on the one it was exported from.
  defp update(Message, stored, doc, targets, _ids, tenant_id) do
    Ash.update(stored, doc |> message_attrs(targets) |> ImportedBy.message(targets.by),
      action: :import_update,
      actor: Alternera.SystemActor.new(),
      tenant: tenant_id
    )
  end

  defp update(Document, stored, doc, targets, ids, tenant_id) do
    with {:ok, attrs} <- file_attrs(doc, targets, ids) do
      Ash.update(stored, ImportedBy.file(attrs, targets.by),
        action: :import_update,
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
    end
  end

  # What the import writes on a message, besides what it is on and when
  # it was added.
  defp message_attrs(doc, targets) do
    %{
      kind: doc["kind"],
      author_name: doc["author"] || "Someone",
      author_person_id: person_id(targets, doc["author_person"]),
      author_user_id: member_id(targets, doc["author_user"]),
      subject: doc["subject"],
      body: doc["body"],
      said_at: parse_time(doc["said_at"]),
      forwarded_by: doc["forwarded_by"],
      recorded_by: doc["recorded_by"],
      copy_sent_to: doc["copy_sent_to"],
      copy_sent_at: past_copy(parse_time(doc["copy_sent_at"])),
      suggestions:
        doc["suggestions"]
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> NormalizeSuggestions.normalize()
    }
  end

  defp file_attrs(doc, targets, ids) do
    with {:ok, data} <- decode(doc["data"]) do
      {:ok,
       %{
         kind: doc["kind"],
         name: doc["name"],
         media_type: doc["media_type"],
         data: data,
         body: doc["body"],
         generated_from: doc["generated_from"],
         author_name: doc["author"],
         author_user_id: member_id(targets, doc["author_user"]),
         drafted: doc["drafted"] == true,
         message_id: Map.get(ids, doc["message"])
       }}
    end
  end

  # Whether the tenant's message or file holds what the import would
  # write. A file's bytes are read only when everything else is the same.
  defp same?(Message, stored, doc, targets, _ids, _tenant_id),
    do: same_fields?(stored, doc |> message_attrs(targets) |> ImportedBy.compared(targets.by))

  defp same?(Document, stored, doc, targets, ids, tenant_id) do
    case file_attrs(doc, targets, ids) do
      {:ok, attrs} ->
        {data, attrs} = attrs |> ImportedBy.compared(targets.by) |> Map.pop(:data)

        same_fields?(bare_author(stored, targets.by), bare_author(attrs, targets.by)) and
          (stored.size || 0) == byte_size(data || "") and
          (data in [nil, ""] or stored_data(stored, tenant_id) == data)

      # Not base64: the update refuses it with that reason.
      {:error, _reason} ->
        false
    end
  end

  # A file is the one of the file whoever imported it.
  defp bare_author(file, nil), do: file

  defp bare_author(file, _by),
    do: %{file | author_name: ImportedBy.author(file.author_name)}

  defp same_fields?(stored, attrs),
    do: Enum.all?(attrs, fn {key, value} -> norm(Map.get(stored, key)) == norm(value) end)

  defp stored_data(document, tenant_id) do
    Document
    |> Ash.Query.filter(id == ^document.id)
    |> Ash.Query.select([:id, :data])
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, %{data: data}} ->
        data

      other ->
        Logger.error(
          "Import: failed to read the bytes of file #{document.id} of #{tenant_id}: " <>
            inspect(other)
        )

        nil
    end
  end

  defp norm(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp norm(value) when is_boolean(value), do: value
  defp norm(nil), do: nil
  defp norm(""), do: nil
  defp norm([]), do: nil
  defp norm(value) when is_atom(value), do: Atom.to_string(value)
  defp norm(value), do: value

  defp decode(nil), do: {:ok, nil}

  defp decode(text) when is_binary(text) do
    case Base.decode64(text, ignore: :whitespace) do
      {:ok, data} -> {:ok, data}
      :error -> {:error, "its data is not base64"}
    end
  end

  defp subject_attrs({:intake, id}), do: %{intake_id: id}
  defp subject_attrs({:system, id}), do: %{system_id: id}
  defp subject_attrs({:person, id}), do: %{person_id: id}

  # The tenant's members by lower-cased email: an author who is a user
  # is named only when a member here has that email.
  defp members(tenant_id) do
    UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        for %{user: %{id: id, email: email}} <- memberships,
            into: %{},
            do: {email |> to_string() |> String.downcase(), id}

      {:error, error} ->
        Logger.error("Import: failed to read the members of #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  defp member_id(targets, email) when is_binary(email),
    do: Map.get(targets.members, email |> String.trim() |> String.downcase())

  defp member_id(_targets, _email), do: nil

  defp person_id(_targets, nil), do: nil

  defp person_id(targets, name) do
    case Map.get(targets.people, name) do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  # ---- Plans -------------------------------------------------------------------

  # `opts[:requests]`: the tenant's request for each request of the file.
  defp targets(tenant_id, opts) do
    with {:ok, requests} <- read_subjects(Intake, tenant_id, load: [intake_type: [:key]]),
         {:ok, systems} <- read_subjects(ExternalSystem, tenant_id, []),
         {:ok, people} <- read_subjects(Person, tenant_id, []),
         {:ok, messages} <- read(Message, tenant_id, false, nil),
         {:ok, documents} <- read_existing_documents(tenant_id) do
      {:ok,
       %{
         by: ImportedBy.of(Keyword.get(opts, :actor), tenant_id),
         file_requests: Keyword.get(opts, :requests, %{}),
         request_ids: MapSet.new(requests, & &1.id),
         request_keys:
           Map.new(requests, &{{&1.intake_type.key, &1.title, time(&1.submitted_at)}, &1.id}),
         systems: Map.new(systems, &{&1.key, &1.id}),
         people: Map.new(people, &{&1.name, &1.id}),
         members: members(tenant_id),
         existing: %{
           Message => existing(messages, & &1.body),
           Document => existing(documents, & &1.name)
         },
         # By subject and creation time alone: one whose text or name
         # changed since. A comment on a task travels with its task.
         existing_at: %{
           Message => messages |> Enum.filter(&is_nil(&1.task_id)) |> existing_at(),
           Document => existing_at(documents)
         }
       }}
    end
  end

  defp read_existing_documents(tenant_id) do
    Document
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, documents} ->
        {:ok, documents}

      {:error, error} ->
        Logger.error("Import: failed to read the files of #{tenant_id}: #{inspect(error)}")
        {:error, "the tenant's files could not be read"}
    end
  end

  # By id, and by subject, author, time and text, each to the record.
  defp existing(records, text) do
    Enum.reduce(records, %{}, fn record, acc ->
      acc
      |> Map.put(record.id, record)
      |> Map.put(
        {subject_of(record), record.author_name, time(record.inserted_at), text.(record)},
        record
      )
    end)
  end

  defp existing_at(records),
    do: Enum.group_by(records, &{subject_of(&1), DateTime.to_unix(&1.inserted_at, :microsecond)})

  defp subject_of(record), do: record.intake_id || record.system_id || record.person_id

  # `{:create, subject}`, `{:update, the stored record, subject}` (it
  # differs from what the import would write), `{:skipped, id}` (it
  # differs, and the importer may not change it), `{:unchanged, id}` or
  # `{:refused, reason}`. Under Create only one the tenant has is
  # unchanged whatever the file says.
  defp plan(doc, targets, resource, mode, ids) do
    with {:ok, subject} <- resolve(doc["on"], targets) do
      case find(doc, subject, targets, resource) do
        nil ->
          {:create, subject}

        stored when mode == :create_only ->
          {:unchanged, stored.id}

        stored ->
          cond do
            same?(resource, stored, doc, targets, ids, stored.tenant_id) ->
              {:unchanged, stored.id}

            ImportedBy.restores?(targets.by) ->
              {:update, stored, subject}

            true ->
              {:skipped, stored.id}
          end
      end
    end
  end

  defp find(doc, subject, targets, resource) do
    existing = Map.fetch!(targets.existing, resource)
    text = if resource == Message, do: doc["body"], else: doc["name"]
    on = elem(subject, 1)

    Map.get(existing, doc["id"]) || Map.get(existing, {on, doc["author"], doc["added"], text}) ||
      with %DateTime{} = at <- parse_time(doc["added"]),
           [stored] <-
             targets.existing_at
             |> Map.fetch!(resource)
             |> Map.get({on, DateTime.to_unix(at, :microsecond)}) do
        stored
      else
        _none_or_many -> nil
      end
  end

  defp resolve(%{"request" => %{"id" => id}}, %{file_requests: here})
       when is_map_key(here, id),
       do: {:ok, {:intake, Map.fetch!(here, id)}}

  defp resolve(%{"request" => %{} = request}, targets) do
    cond do
      MapSet.member?(targets.request_ids, request["id"]) ->
        {:ok, {:intake, request["id"]}}

      id =
          Map.get(
            targets.request_keys,
            {request["type"], request["title"], request["submitted_at"]}
          ) ->
        if id == :in_file, do: {:ok, {:intake, :in_file}}, else: {:ok, {:intake, id}}

      true ->
        {:refused, "its request #{inspect(request["title"])} is neither here nor in the file"}
    end
  end

  defp resolve(%{"system" => key}, targets) when is_binary(key) do
    case Map.get(targets.systems, key) do
      nil -> {:refused, "its system #{key} is neither here nor in the file"}
      id -> {:ok, {:system, id}}
    end
  end

  defp resolve(%{"person" => name}, targets) when is_binary(name) do
    case Map.get(targets.people, name) do
      nil -> {:refused, "its person #{name} is neither here nor in the file"}
      id -> {:ok, {:person, id}}
    end
  end

  defp resolve(_on, _targets), do: {:refused, "it does not say what it is on"}

  # The hourly copy limits (`Threads`) count `copy_sent_at` across every
  # tenant: a copy an import brings was not mailed from here, so its time
  # is kept, but never within the last hour, where it would use up a
  # person's or a member's copies everywhere.
  defp past_copy(nil), do: nil

  defp past_copy(at) do
    latest = DateTime.add(DateTime.utc_now(), -3601, :second)
    if DateTime.compare(at, latest) == :gt, do: latest, else: at
  end

  defp parse_time(nil), do: nil

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp parse_time(_other), do: nil
end
