defmodule Alternera.Mcp.ConversationTools do
  @moduledoc """
  MCP tools for the conversation and documents of a request, a system and a
  person (plan 072 phase 4): read what was said and handed over, add a
  message or write down what someone else said (with a copy mailed to them
  on request), suggest the answers a message changes (a person applies
  them), and read and write pages.

  A subject is named by `on` (`request`, `system` or `person`) and `id`
  (a request's id, a system's id or key, a person's id or name). Each tool
  runs as the key's user under the records' policies, through
  `Conversations.Threads`: every member of the tenant reads and adds.
  An assistant conversation's key writes as the assistant: its message is
  marked as the assistant's and its page as drafted.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.TenantFeatures

  @on_doc "request, system or person"
  @members [:tenant_admin, :developer, :log_viewer]

  json_api do
    type "conversation-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/messages/search", :list_messages
      route :post, "/messages", :add_message
      route :post, "/messages/:message/suggestions", :suggest_answers
      route :get, "/documents/search", :list_documents
      route :get, "/documents/:document/content", :read_document
      route :post, "/documents/pages", :write_page
    end
  end

  actions do
    action :list_messages, :map do
      description "What was said about a request, system or person, with source and suggestions, oldest first."

      argument :on, :string, allow_nil?: false, description: @on_doc

      argument :id, :string,
        allow_nil?: false,
        description: "Its id, or a system's key or a person's name"

      argument :which, :string do
        description "said or about"
      end

      run fn input, context ->
        with_context(context, "list_messages", fn tenant_id, actor ->
          with {:ok, subject} <- subject(tenant_id, actor, input.arguments),
               {:ok, messages} <- Threads.messages(tenant_id, actor, subject) do
            messages = Threads.only(messages, subject, input.arguments[:which])
            {:ok, %{messages: Enum.map(messages, &format_message/1), count: length(messages)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the messages", error)
          end
        end)
      end
    end

    action :add_message, :map do
      description "Add a message to a request, a system or a person: a note, a question for the requester, or what someone else said, with who said it."

      argument :on, :string, allow_nil?: false, description: @on_doc

      argument :id, :string,
        allow_nil?: false,
        description: "Its id, or a system's key or a person's name"

      argument :body, :string, allow_nil?: false, description: "What was said, as plain text"

      argument :kind, :atom do
        description "note by default"
        constraints one_of: [:note, :question, :mail, :chat, :call, :meeting]
      end

      argument :author, :string, description: "Who said it: name, id or address in People"

      argument :subject, :string, description: "A mail's subject"

      argument :said_at, :utc_datetime, description: "When it was said"

      argument :copy, :boolean, description: "Mail the author a copy"

      run fn input, context ->
        with_context(context, "add_message", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, subject} <- subject(tenant_id, actor, args),
               {:ok, message, copy} <- add(tenant_id, actor, subject, args) do
            {:ok, message |> format_message() |> Map.merge(copy_fields(copy))}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("add the message", error)
          end
        end)
      end
    end

    action :suggest_answers, :map do
      description "Suggest the answers a message on a request changes. Each shows under the message for a person to apply or dismiss; nothing changes until they do."

      argument :message, :string, allow_nil?: false, description: "The message's id"

      argument :suggestions, {:array, :map} do
        allow_nil? false

        description "Each {answer, value, reason, starts_on}: answer a question key (get_request lists them), value its new answer, starts_on an optional YYYY-MM-DD it starts on"
      end

      run fn input, context ->
        with_context(context, "suggest_answers", fn tenant_id, actor ->
          with {:ok, message} <- fetch_message(tenant_id, actor, input.arguments.message),
               {:ok, message} <- Threads.suggest(message, actor, input.arguments.suggestions) do
            {:ok, format_message(message)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("suggest answers", error)
          end
        end)
      end
    end

    action :list_documents, :map do
      description "The documents of a request, a system or a person: uploaded files, pages written here and generated documents, newest first."

      argument :on, :string, allow_nil?: false, description: @on_doc

      argument :id, :string,
        allow_nil?: false,
        description: "Its id, or a system's key or a person's name"

      run fn input, context ->
        with_context(context, "list_documents", fn tenant_id, actor ->
          with {:ok, subject} <- subject(tenant_id, actor, input.arguments),
               {:ok, documents} <- Threads.documents(tenant_id, actor, subject) do
            {:ok, %{documents: Enum.map(documents, &format_document/1), count: length(documents)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the documents", error)
          end
        end)
      end
    end

    action :read_document, :map do
      description "A page's or generated document's text, or an uploaded text file's content (at most 200 KB); other files by name and size only."

      argument :document, :string, allow_nil?: false, description: "The document's id"

      run fn input, context ->
        with_context(context, "read_document", fn tenant_id, actor ->
          with {:ok, document} <- fetch_document(tenant_id, actor, input.arguments.document),
               {:ok, text} <- file_text(tenant_id, actor, document) do
            {:ok, document |> format_document() |> Map.put(:text, text)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the document", error)
          end
        end)
      end
    end

    action :write_page, :map do
      description "Write a page (Markdown) on a request, a system or a person, or change one by its id. The assistant's page is marked drafted until a person changes it."

      argument :on, :string, description: @on_doc <> "; with id, for a new page"

      argument :id, :string, description: "Its id, or a system's key or a person's name"

      argument :page, :string, description: "A page's id, to change it"
      argument :name, :string, description: "The page's title"
      argument :body, :string, description: "The page's text, Markdown"

      run fn input, context ->
        with_context(context, "write_page", fn tenant_id, actor ->
          args = input.arguments
          attrs = args |> Map.take([:name, :body]) |> Map.reject(fn {_k, v} -> is_nil(v) end)

          result =
            case args[:page] do
              page when is_binary(page) ->
                with {:ok, document} <- fetch_document(tenant_id, actor, page) do
                  Threads.edit_page(document, actor, attrs)
                end

              nil ->
                with {:ok, subject} <- subject(tenant_id, actor, args) do
                  Threads.write_page(tenant_id, actor, subject, Map.put_new(attrs, :name, "Page"))
                end
            end

          case result do
            {:ok, document} -> {:ok, format_document(document)}
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("write the page", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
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

  # The tools stay while Requests or Systems is on
  # (`Alternera.TenantFeatures`), so each subject is asked.
  defp subject(tenant_id, actor, %{on: on} = args) do
    feature = if on == "request", do: :requests, else: :systems

    if TenantFeatures.off?(tenant_id, feature),
      do: {:error, "#{TenantFeatures.get(feature).name} is turned off for this tenant"},
      else: find_subject(tenant_id, actor, args)
  end

  defp subject(tenant_id, actor, args), do: find_subject(tenant_id, actor, args)

  defp find_subject(_tenant_id, _actor, %{on: "request", id: id}) when is_binary(id),
    do: {:ok, {:intake, id}}

  defp find_subject(tenant_id, actor, %{on: "system", id: id}) when is_binary(id) do
    case Systems.get(tenant_id, actor, id) do
      {:ok, %{id: system_id}} -> {:ok, {:system, system_id}}
      {:ok, nil} -> {:error, "System not found: #{id}"}
      {:error, error} -> {:error, error}
    end
  end

  defp find_subject(tenant_id, actor, %{on: "person", id: id}) when is_binary(id) do
    case People.get(tenant_id, actor, id) do
      {:ok, %{id: person_id}} -> {:ok, {:person, person_id}}
      {:ok, nil} -> {:error, "Person not found: #{id}"}
      {:error, error} -> {:error, error}
    end
  end

  defp find_subject(_tenant_id, _actor, _args),
    do: {:error, "Name what it is on: on (#{@on_doc}) and id"}

  # What someone else said goes through `Threads.record_said/5`: People
  # matched case aside, a new name added, a copy on request.
  defp add(tenant_id, actor, subject, %{author: author} = args)
       when is_binary(author) and author != "" do
    kind = args[:kind] || :note

    if kind in [:mail, :chat, :call, :meeting] do
      Threads.record_said(
        tenant_id,
        actor,
        subject,
        %{
          name: author,
          how: kind,
          body: args.body,
          subject: args[:subject],
          said_at: args[:said_at],
          copy: args[:copy] == true
        },
        Threads.copy_context(tenant_id, actor, subject)
      )
    else
      added(Threads.add_message(tenant_id, actor, subject, message_attrs(tenant_id, actor, args)))
    end
  end

  defp add(tenant_id, actor, subject, args),
    do:
      added(Threads.add_message(tenant_id, actor, subject, message_attrs(tenant_id, actor, args)))

  defp added({:ok, message}), do: {:ok, message, :none}
  defp added(error), do: error

  defp message_attrs(tenant_id, actor, args) do
    author = args[:author]

    person =
      with name when is_binary(name) <- author,
           {:ok, %{} = person} <- People.get(tenant_id, actor, name) do
        person
      else
        _ -> nil
      end

    %{
      kind: args[:kind] || :note,
      body: args.body,
      author_name: author,
      author_person_id: person && person.id,
      subject: args[:subject],
      said_at: args[:said_at]
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp fetch_message(tenant_id, actor, id) do
    case Threads.get_message(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Message not found: #{id}"}
      other -> other
    end
  end

  defp fetch_document(tenant_id, actor, id) do
    case Threads.get_document(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Document not found: #{id}"}
      other -> other
    end
  end

  @text_limit 200 * 1024

  defp file_text(tenant_id, actor, %{kind: :file} = document) do
    if text_type?(document.media_type) and (document.size || 0) <= @text_limit do
      case Threads.get_document_data(tenant_id, actor, document.id) do
        {:ok, %{data: data}} when is_binary(data) ->
          if String.valid?(data), do: {:ok, data}, else: {:ok, nil}

        {:ok, _none} ->
          {:ok, nil}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, nil}
    end
  end

  defp file_text(_tenant_id, actor, document), do: Threads.text(document, actor)

  defp text_type?(nil), do: false

  defp text_type?(type),
    do:
      String.starts_with?(type, "text/") or
        type in ~w(application/json application/xml application/yaml)

  defp on_title(record) do
    case Map.get(record, :on) do
      %{title: title} -> title
      _ -> nil
    end
  end

  defp format_message(message) do
    %{
      id: message.id,
      kind: message.kind,
      author: message.author_name,
      recorded_by: message.recorded_by,
      copy_sent_to: message.copy_sent_to,
      subject: message.subject,
      body: message.body,
      said_at: message.said_at,
      on_request: on_title(message),
      suggestions: message.suggestions
    }
    |> put_task(message)
  end

  # A comment on a task names the task and the comment it answers.
  defp put_task(map, %{task: %{id: id, title: title}} = message),
    do: Map.merge(map, %{task: %{id: id, title: title}, reply_to: message.reply_to_id})

  defp put_task(map, _message), do: map

  defp format_document(document) do
    %{
      id: document.id,
      kind: document.kind,
      name: document.name,
      media_type: document.media_type,
      size: document.size,
      origin: Threads.origin(document),
      drafted: document.drafted,
      on_request: on_title(document),
      added: document.inserted_at
    }
  end

  # A copy that did not go says why (`Threads.record_said/5`).
  defp copy_fields({:not_sent, reason}), do: %{copy: :not_sent, copy_reason: reason}
  defp copy_fields(copy), do: %{copy: copy}
end
