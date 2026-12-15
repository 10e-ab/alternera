defmodule Alternera.Conversations.Threads do
  @moduledoc """
  The operations on messages and documents that the pages, the MCP tools
  and the import share, run as the acting user under the resources'
  policies.

  A subject is `{:intake, id}`, `{:system, id}` or `{:person, id}`. What a
  subject shows:

    * a request: its own;
    * a system: its own, and those of every request that names it
      (`Intake.system_ids`), each marked with its request;
    * a person: those on them, and the messages they said
      (`author_person_id`).

  Messages are oldest first, as a conversation reads; documents newest
  first.
  """

  require Ash.Query
  require Logger

  alias Alternera.Conversations.Document
  alias Alternera.Conversations.Message
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions

  @type subject :: {:intake | :system | :person, String.t()}

  @subject_field %{intake: :intake_id, system: :system_id, person: :person_id}
  @list_limit 500

  # ---- Reading --------------------------------------------------------------

  @doc """
  The messages a subject shows, oldest first, each with `:on`, the request
  it came from when that is not the subject itself (`%{id, title}` or nil).
  """
  @spec messages(String.t(), term(), subject()) :: {:ok, [map()]} | {:error, term()}
  def messages(tenant_id, actor, subject) do
    with {:ok, requests} <- requests_of(tenant_id, actor, subject),
         {:ok, messages} <-
           read(Message, tenant_id, actor, filter(Message, subject, Map.keys(requests))) do
      messages =
        messages
        |> Enum.sort_by(& &1.said_at, DateTime)
        |> Enum.map(&Map.put(&1, :on, on(&1, subject, requests)))

      {:ok, messages}
    end
  end

  @doc "The documents a subject shows, newest first, each with `:on` as in `messages/3`."
  @spec documents(String.t(), term(), subject()) :: {:ok, [map()]} | {:error, term()}
  def documents(tenant_id, actor, subject) do
    with {:ok, requests} <- requests_of(tenant_id, actor, subject),
         {:ok, documents} <-
           read(Document, tenant_id, actor, filter(Document, subject, Map.keys(requests))) do
      documents =
        documents
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
        |> Enum.map(&Map.put(&1, :on, on(&1, subject, requests)))

      {:ok, documents}
    end
  end

  @doc "How many messages and documents a subject shows: `%{messages: n, documents: n}`."
  @spec counts(String.t(), term(), subject()) :: %{
          messages: non_neg_integer(),
          documents: non_neg_integer()
        }
  def counts(tenant_id, actor, subject) do
    with {:ok, requests} <- requests_of(tenant_id, actor, subject),
         {:ok, messages} <-
           count(Message, tenant_id, actor, filter(Message, subject, Map.keys(requests))),
         {:ok, documents} <-
           count(Document, tenant_id, actor, filter(Document, subject, Map.keys(requests))) do
      %{messages: messages, documents: documents}
    else
      {:error, error} ->
        Logger.error("Conversations: failed to count for #{inspect(subject)}: #{inspect(error)}")
        %{messages: 0, documents: 0}
    end
  end

  @doc "One message, or `{:ok, nil}`."
  def get_message(tenant_id, actor, id) do
    Message
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "One document, without its bytes, or `{:ok, nil}`."
  def get_document(tenant_id, actor, id) do
    Document
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "One uploaded document with its bytes, or `{:ok, nil}`."
  def get_document_data(tenant_id, actor, id) do
    Document
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:data])
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc """
  A page's or a generated document's Markdown: a page's body, or for a
  generated one what it is drawn from as it is now (a request's brief).
  """
  @spec text(map(), term()) :: {:ok, String.t()} | {:error, term()}
  def text(%{kind: :page, body: body}, _actor), do: {:ok, body || ""}

  def text(
        %{kind: :generated, generated_from: "brief", intake_id: id, tenant_id: tenant_id},
        actor
      )
      when is_binary(id) do
    case Submissions.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, intake} -> {:ok, Markdown.render(intake, links: Submissions.resolve_links(intake))}
      {:error, error} -> {:error, error}
    end
  end

  def text(_document, _actor), do: {:error, :not_text}

  defp requests_of(tenant_id, actor, {:system, id}) do
    case Submissions.for_system(tenant_id, actor, id) do
      {:ok, intakes} -> {:ok, Map.new(intakes, &{&1.id, %{id: &1.id, title: &1.title}})}
      {:error, error} -> {:error, error}
    end
  end

  defp requests_of(tenant_id, actor, {:person, id}) do
    # Messages a person said on requests are marked with the request.
    query =
      Message
      |> Ash.Query.filter(author_person_id == ^id and not is_nil(intake_id))
      |> Ash.Query.load(:intake)

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, messages} ->
        {:ok,
         messages
         |> Enum.filter(& &1.intake)
         |> Map.new(&{&1.intake.id, %{id: &1.intake.id, title: &1.intake.title}})}

      {:error, error} ->
        {:error, error}
    end
  end

  defp requests_of(_tenant_id, _actor, {:intake, _id}), do: {:ok, %{}}

  defp filter(resource, {:intake, id}, _requests),
    do: Ash.Query.filter(resource, intake_id == ^id)

  defp filter(resource, {:system, id}, requests),
    do: Ash.Query.filter(resource, system_id == ^id or intake_id in ^requests)

  defp filter(Message, {:person, id}, _requests),
    do: Ash.Query.filter(Message, person_id == ^id or author_person_id == ^id)

  defp filter(Document, {:person, id}, _requests),
    do: Ash.Query.filter(Document, person_id == ^id)

  defp read(_resource, tenant_id, actor, query) do
    query
    |> Ash.Query.limit(@list_limit)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp count(_resource, tenant_id, actor, query),
    do: Ash.count(query, actor: actor, tenant: tenant_id)

  defp on(%{intake_id: id}, {:intake, id}, _requests), do: nil
  defp on(%{intake_id: nil}, _subject, _requests), do: nil
  defp on(%{intake_id: id}, _subject, requests), do: Map.get(requests, id)

  # ---- Messages -------------------------------------------------------------

  @doc """
  Adds a message to a subject. `attrs`: `kind` (note, question, mail, chat),
  `body`, and for a mail `subject`, `author_name`, `author_person_id`,
  `said_at`, `forwarded_by`.
  """
  @spec add_message(String.t(), term(), subject(), map()) :: {:ok, Message.t()} | {:error, term()}
  def add_message(tenant_id, actor, {kind, id}, attrs) do
    attrs = Map.put(attrs, Map.fetch!(@subject_field, kind), id)
    Ash.create(Message, attrs, action: :add, actor: actor, tenant: tenant_id)
  end

  @doc """
  Keeps the text a request was started from as its first message (kind
  `:pasted`, said by the requester when it was started). Does nothing for a
  request without one.
  """
  @spec record_source(map(), term()) :: {:ok, Message.t() | nil} | {:error, term()}
  def record_source(%{source_text: text} = intake, actor) when is_binary(text) and text != "" do
    add_message(intake.tenant_id, actor, {:intake, intake.id}, %{
      kind: :pasted,
      body: text,
      said_at: intake.inserted_at
    })
  end

  def record_source(_intake, _actor), do: {:ok, nil}

  @doc "Deletes a message: its author's own, or any for a tenant admin."
  def delete_message(message, actor),
    do: Ash.destroy(message, actor: actor, tenant: message.tenant_id)

  @doc """
  Attaches suggested answers to a message on a request: each
  `%{answer, value, reason}`, `answer` a key of the request's questions.
  An answer key the request does not ask is refused.
  """
  @spec suggest(Message.t(), term(), [map()]) :: {:ok, Message.t()} | {:error, term()}
  def suggest(%Message{intake_id: intake_id} = message, actor, suggestions)
      when is_binary(intake_id) do
    with {:ok, intake} <- request(message, actor),
         :ok <- known_answers(intake, suggestions) do
      Ash.update(message, %{add: suggestions},
        action: :suggest,
        actor: actor,
        tenant: message.tenant_id
      )
    end
  end

  def suggest(_message, _actor, _suggestions),
    do: {:error, "only a message on a request takes suggestions"}

  @doc """
  Applies one open suggestion: the request's answer becomes its value, the
  message is kept as the answer's source, and the suggestion is marked
  applied. Refused, with nothing changed, when the request cannot be
  edited by the actor or the suggestion is not open.
  """
  @spec apply_suggestion(Message.t(), term(), String.t()) :: {:ok, Message.t()} | {:error, term()}
  def apply_suggestion(%Message{} = message, actor, suggestion_id) do
    with {:ok, suggestion} <- open_suggestion(message, suggestion_id),
         {:ok, intake} <- request(message, actor),
         {:ok, _intake} <-
           Submissions.save(intake, actor, %{
             answers: Map.put(intake.answers, suggestion["answer"], suggestion["value"]),
             answer_sources:
               Map.put(intake.answer_sources || %{}, suggestion["answer"], message.id)
           }) do
      settle(message, actor, suggestion_id, :applied)
    end
  end

  @doc "Dismisses one open suggestion."
  def dismiss_suggestion(%Message{} = message, actor, suggestion_id) do
    with {:ok, _suggestion} <- open_suggestion(message, suggestion_id) do
      settle(message, actor, suggestion_id, :dismissed)
    end
  end

  defp settle(message, actor, id, state) do
    Ash.update(message, %{suggestion_id: id, state: state},
      action: :settle,
      actor: actor,
      tenant: message.tenant_id
    )
  end

  defp open_suggestion(message, id) do
    case Enum.find(message.suggestions, &(&1["id"] == id and &1["state"] == "open")) do
      nil -> {:error, "that suggestion is not open any more"}
      suggestion -> {:ok, suggestion}
    end
  end

  defp request(message, actor) do
    case Submissions.get(message.tenant_id, actor, message.intake_id) do
      {:ok, nil} -> {:error, "the request is not there"}
      other -> other
    end
  end

  defp known_answers(intake, suggestions) do
    {:ok, version} = Submissions.version(intake)
    keys = MapSet.new(version.fields, & &1["key"])

    unknown =
      suggestions
      |> Enum.map(&to_string(&1["answer"] || &1[:answer]))
      |> Enum.reject(&MapSet.member?(keys, &1))

    if unknown == [],
      do: :ok,
      else: {:error, "the request asks no question #{Enum.join(unknown, ", ")}"}
  end

  # ---- Documents ------------------------------------------------------------

  @doc "Keeps an uploaded file on a subject: `%{name, media_type, data}` (and `message_id`)."
  def upload(tenant_id, actor, {kind, id}, attrs) do
    attrs = Map.put(attrs, Map.fetch!(@subject_field, kind), id)
    Ash.create(Document, attrs, action: :upload, actor: actor, tenant: tenant_id)
  end

  @doc "Writes a page on a subject: `%{name, body}`."
  def write_page(tenant_id, actor, {kind, id}, attrs) do
    attrs = Map.put(attrs, Map.fetch!(@subject_field, kind), id)
    Ash.create(Document, attrs, action: :write, actor: actor, tenant: tenant_id)
  end

  @doc "Changes a page's name or text."
  def edit_page(document, actor, attrs),
    do: Ash.update(document, attrs, action: :edit_page, actor: actor, tenant: document.tenant_id)

  @doc "Adds a request's brief as a document that follows the request."
  def add_brief(tenant_id, actor, intake) do
    Ash.create(
      Document,
      %{intake_id: intake.id, name: "Brief: " <> intake.title, generated_from: "brief"},
      action: :generate,
      actor: actor,
      tenant: tenant_id
    )
  end

  @doc "Deletes a document: its author's own, or any for a tenant admin."
  def delete_document(document, actor),
    do: Ash.destroy(document, actor: actor, tenant: document.tenant_id)

  @doc "Where a document came from, in words."
  @spec origin(map()) :: String.t()
  def origin(%{kind: :file, message_id: id} = doc) when is_binary(id),
    do: "Attached to a message" <> by(doc)

  def origin(%{kind: :file} = doc), do: "Uploaded" <> by(doc)
  def origin(%{kind: :page, drafted: true}), do: "Drafted by the assistant"

  def origin(%{kind: :page, author_name: "Assistant"}),
    do: "Drafted by the assistant, then changed here"

  def origin(%{kind: :page} = doc), do: "Written here" <> by(doc)
  def origin(%{kind: :generated, generated_from: "brief"}), do: "Generated from the request"
  def origin(%{kind: :generated}), do: "Generated"

  defp by(%{author_name: name}) when is_binary(name) and name != "", do: " by " <> name
  defp by(_doc), do: ""
end
