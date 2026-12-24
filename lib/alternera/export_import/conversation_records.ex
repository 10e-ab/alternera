defmodule Alternera.ExportImport.ConversationRecords do
  @moduledoc """
  The conversation and documents of requests, systems and people (plan
  072 phase 4) in an export, format version 23: each message under
  `messages/<id>.yaml`, each document under `files/<id>.yaml`, written
  only when the export carries the requests (`requests: true`), since a
  conversation is a record of what happened, as a request is.

  What a message or file is on travels by name: a request by its id with
  its type key, title and submission time, a system by its key, a person
  by their name; a message's sender in People by name, a user by email.
  An uploaded file's bytes travel as base64.

  The import runs after the requests, systems and people. It finds the
  request by its id, or else by its type, title and submission time (what
  an imported request keeps), the system by key and the person by name; a
  message or file whose subject is in neither the tenant nor the file is
  refused with that reason. One the tenant already has (the same id, or
  the same subject, author, time and text) is left as it is: an import
  never changes one. A comment on a task is not here: it travels with
  its task (`ExportImport.WorkRecords`). Every write runs as the system actor through the
  resources' `:import` actions. A message's answer sources on its request
  are not rewritten: they keep pointing at the message by its old id when
  the message got a new one.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Conversations.Document
  alias Alternera.Conversations.Message
  alias Alternera.ErrorMessage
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
  """
  @spec preview([map()], [map()], String.t(), map()) :: {map(), [map()], [String.t()]}
  def preview([], [], _tenant_id, _file), do: {%{}, [], []}

  def preview(messages, files, tenant_id, file) do
    case targets(tenant_id) do
      {:ok, targets} ->
        targets = add_file_subjects(targets, file)
        message_plan = Enum.map(messages, &{&1, plan(&1, targets, Message)})
        file_plan = Enum.map(files, &{&1, plan(&1, targets, Document)})

        changes =
          for {doc, {:create, _}} <- message_plan ++ file_plan do
            %{
              resource_type: if(Map.has_key?(doc, "name"), do: "file", else: "message"),
              name: name(doc),
              action: :create,
              diff: %{},
              errors: []
            }
          end

        errors =
          for {doc, {:refused, reason}} <- message_plan ++ file_plan,
              do: "#{name(doc)}: #{reason}"

        {%{conversation_messages: count(message_plan), conversation_files: count(file_plan)},
         changes, errors}

      {:error, message} ->
        {%{}, [], [message]}
    end
  end

  defp count(plan) do
    %{
      create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
      update: 0,
      skip: Enum.count(plan, &match?({_, {action, _}} when action in [:unchanged, :refused], &1))
    }
  end

  defp name(%{"name" => name}), do: "file #{name}"
  defp name(doc), do: "message from #{doc["author"] || "someone"} (#{doc["said_at"]})"

  # Subjects the same file brings: they will exist when the import reaches
  # the conversations.
  defp add_file_subjects(targets, file) do
    %{
      targets
      | request_keys:
          Enum.reduce(Map.get(file, :requests, []), targets.request_keys, fn doc, acc ->
            Map.put(acc, {doc["type"], doc["title"], doc["submitted_at"]}, :in_file)
          end),
        systems:
          Enum.reduce(
            Map.get(file, :systems, []),
            targets.systems,
            &Map.put(&2, &1["key"], :in_file)
          ),
        people:
          Enum.reduce(
            Map.get(file, :people, []),
            targets.people,
            &Map.put(&2, &1["name"], :in_file)
          )
    }
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's messages, then its files, into `tenant_id`, counting
  into `results` under `:conversation_messages` and `:conversation_files`. Runs as the system actor.
  """
  @spec apply(map(), [map()], [map()], String.t()) :: map()
  def apply(results, [], [], _tenant_id), do: results

  def apply(results, messages, files, tenant_id) do
    results = Map.merge(Map.new(@groups, &{&1, @empty_group}), results)

    case targets(tenant_id) do
      {:ok, targets} ->
        {results, ids} =
          write_all(results, :conversation_messages, messages, targets, %{}, tenant_id)

        {results, _ids} = write_all(results, :conversation_files, files, targets, ids, tenant_id)
        results

      {:error, message} ->
        results
        |> fail_all(:conversation_messages, messages, message)
        |> fail_all(:conversation_files, files, message)
    end
  end

  defp write_all(results, group, docs, targets, ids, tenant_id) do
    resource = if group == :conversation_messages, do: Message, else: Document

    Enum.reduce(docs, {results, ids}, fn doc, {acc, ids} ->
      case plan(doc, targets, resource) do
        {:create, subject} ->
          case create(resource, doc, subject, targets, ids, tenant_id) do
            {:ok, record} ->
              {update_in(acc, [group, :created], &(&1 + 1)), Map.put(ids, doc["id"], record.id)}

            {:error, error} ->
              Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
              {refuse(acc, group, name(doc), ErrorMessage.human(error)), ids}
          end

        {:unchanged, id} ->
          {update_in(acc, [group, :unchanged], &(&1 + 1)), Map.put(ids, doc["id"], id)}

        {:refused, reason} ->
          {refuse(acc, group, name(doc), reason), ids}
      end
    end)
  end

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
      |> Map.merge(%{
        kind: doc["kind"],
        author_name: doc["author"] || "Someone",
        author_person_id: person_id(targets, doc["author_person"]),
        subject: doc["subject"],
        body: doc["body"],
        said_at: parse_time(doc["said_at"]),
        forwarded_by: doc["forwarded_by"],
        recorded_by: doc["recorded_by"],
        copy_sent_to: doc["copy_sent_to"],
        copy_sent_at: past_copy(parse_time(doc["copy_sent_at"])),
        suggestions: List.wrap(doc["suggestions"]),
        inserted_at: parse_time(doc["added"])
      })
      |> Map.reject(fn {_k, v} -> is_nil(v) end),
      action: :import,
      actor: Alternera.SystemActor.new(),
      tenant: tenant_id
    )
  end

  defp create(Document, doc, subject, _targets, ids, tenant_id) do
    with {:ok, data} <- decode(doc["data"]) do
      Ash.create(
        Document,
        subject_attrs(subject)
        |> Map.merge(%{
          kind: doc["kind"],
          name: doc["name"],
          media_type: doc["media_type"],
          data: data,
          body: doc["body"],
          generated_from: doc["generated_from"],
          author_name: doc["author"],
          drafted: doc["drafted"] == true,
          message_id: Map.get(ids, doc["message"]),
          inserted_at: parse_time(doc["added"])
        })
        |> Map.reject(fn {_k, v} -> is_nil(v) end),
        action: :import,
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
    end
  end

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

  defp person_id(_targets, nil), do: nil

  defp person_id(targets, name) do
    case Map.get(targets.people, name) do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  # ---- Plans -------------------------------------------------------------------

  defp targets(tenant_id) do
    with {:ok, requests} <- read_subjects(Intake, tenant_id, load: [intake_type: [:key]]),
         {:ok, systems} <- read_subjects(ExternalSystem, tenant_id, []),
         {:ok, people} <- read_subjects(Person, tenant_id, []),
         {:ok, messages} <- read(Message, tenant_id, false, nil),
         {:ok, documents} <- read_existing_documents(tenant_id) do
      {:ok,
       %{
         request_ids: MapSet.new(requests, & &1.id),
         request_keys:
           Map.new(requests, &{{&1.intake_type.key, &1.title, time(&1.submitted_at)}, &1.id}),
         systems: Map.new(systems, &{&1.key, &1.id}),
         people: Map.new(people, &{&1.name, &1.id}),
         existing: %{
           Message => existing(messages, & &1.body),
           Document => existing(documents, & &1.name)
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

  # By id, and by subject, author, time and text, each to the record's id.
  defp existing(records, text) do
    Enum.reduce(records, %{}, fn record, acc ->
      acc
      |> Map.put(record.id, record.id)
      |> Map.put(
        {subject_of(record), record.author_name, time(record.inserted_at), text.(record)},
        record.id
      )
    end)
  end

  defp subject_of(record), do: record.intake_id || record.system_id || record.person_id

  defp plan(doc, targets, resource) do
    with {:ok, subject} <- resolve(doc["on"], targets) do
      existing = Map.fetch!(targets.existing, resource)
      text = if resource == Message, do: doc["body"], else: doc["name"]
      key = {elem(subject, 1), doc["author"], doc["added"], text}

      case Map.get(existing, doc["id"]) || Map.get(existing, key) do
        nil -> {:create, subject}
        id -> {:unchanged, id}
      end
    end
  end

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
