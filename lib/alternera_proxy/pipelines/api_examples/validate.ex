defmodule AlterneraProxy.Pipelines.ApiExamples.Validate do
  @moduledoc """
  The save check of a `Pipelines.ApiExample`:

    * an operation as the `Operations` key writes one (`GET /orders`: a
      method OpenAPI has, in capitals, a space, a path starting with `/`)
      and a key that is not blank;
    * on a rename, a key no other example of the definition's operation
      has, read here and refused under `key`. A create is not read for:
      the `unique_scenario` identity refuses a taken key when the row is
      written, under `key` and in the same words
      (`ApiExample.key_taken_message/0`), as it does a rename that races
      past this read. Inside a caller's transaction that refusal leaves
      the transaction failed, so a caller that goes on after a refused
      create looks the key up first (the importers do);
    * labels as a schema's (`SchemaRegistry.Validate.check_labels/1`);
    * a body that is a scenario (`ApiDefinitions.Examples.check_body/1`),
      within `ApiExample.max_body_bytes/0` as JSON;
    * when the body or the operation changes, a definition that has the
      operation and every part the body names: its parameters, its request
      body media type, its response statuses, their media types and headers
      (`ApiDefinitions.Examples.missing/2`). A save that changes only the
      labels of a detached example goes through, and so does an archive
      import (`keep_detached` in the context), which brings an example as
      the other tenant had it, detached or not.

  The document is the stored definition's, read as the system, or the one
  a caller lends in the context (`definition_document`), as an import does
  for the definition it writes in the same transaction.
  """

  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.SchemaRegistry.Validate, as: SchemaValidate
  alias AlterneraProxy.SystemActor

  @max_body_bytes ApiExample.max_body_bytes()

  @impl true
  def validate(changeset, _opts, _context) do
    get = &Ash.Changeset.get_attribute(changeset, &1)

    with :ok <- operation(get.(:operation)),
         :ok <- key(get.(:key)),
         :ok <- free_key(changeset, get),
         :ok <- SchemaValidate.check_labels(get.(:labels)),
         :ok <- body(get.(:body)) do
      if (changeset.action_type == :create or
            Ash.Changeset.changing_attribute?(changeset, :body)) and
           not Map.get(changeset.context, :keep_detached, false),
         do: fits(changeset, get),
         else: :ok
    end
  end

  @doc "Whether `operation` is written as an `Operations` key."
  @spec operation?(term()) :: boolean()
  def operation?(operation) when is_binary(operation) do
    case String.split(operation, " ", parts: 2) do
      [method, "/" <> _ = _path] ->
        String.downcase(method) in Operations.methods() and method == String.upcase(method)

      _other ->
        false
    end
  end

  def operation?(_operation), do: false

  defp operation(operation) do
    if operation?(operation),
      do: :ok,
      else:
        {:error,
         field: :operation,
         message: "must be a method in capitals, a space and a path (GET /orders/{id})"}
  end

  defp key(key) when is_binary(key) do
    if String.trim(key) == "" or key != String.trim(key),
      do: {:error, field: :key, message: "must be a name without spaces around it"},
      else: :ok
  end

  defp key(_key), do: {:error, field: :key, message: "is required"}

  # A rename only: a create is left to the identity (the moduledoc).
  defp free_key(changeset, get) do
    if changeset.action_type == :update and Ash.Changeset.changing_attribute?(changeset, :key),
      do: free_key(changeset.data.id, get.(:tenant_id), get),
      else: :ok
  end

  defp free_key(_id, nil, _get), do: :ok

  defp free_key(id, tenant_id, get) do
    {definition_id, operation, key} = {get.(:api_definition_id), get.(:operation), get.(:key)}

    ApiExample
    |> Ash.Query.filter(
      api_definition_id == ^definition_id and operation == ^operation and key == ^key
    )
    |> Ash.Query.select([:id])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        if Enum.all?(rows, &(&1.id == id)),
          do: :ok,
          else: {:error, field: :key, message: ApiExample.key_taken_message()}

      {:error, error} ->
        Logger.error(
          "Failed to read the examples keyed #{inspect(key)} of #{inspect(operation)} in " <>
            "tenant #{inspect(tenant_id)} for an example's save check: #{inspect(error)}"
        )

        {:error, field: :key, message: "could not be checked against the other examples"}
    end
  end

  defp body(body) do
    with :ok <- size(body) do
      case Examples.check_body(body) do
        :ok -> :ok
        {:error, messages} -> {:error, field: :body, message: Enum.join(messages, "; ")}
      end
    end
  end

  defp size(body) do
    case Jason.encode(body) do
      {:ok, json} when byte_size(json) > @max_body_bytes ->
        {:error,
         field: :body,
         message: "is #{byte_size(json)} bytes as JSON, over #{ApiExample.max_body_bytes()}"}

      {:ok, _json} ->
        :ok

      {:error, _error} ->
        {:error, field: :body, message: "does not write as JSON"}
    end
  end

  defp fits(changeset, get) do
    case document(changeset, get.(:tenant_id), get.(:api_definition_id)) do
      {:ok, document} ->
        case Examples.missing(document, %{operation: get.(:operation), body: get.(:body)}) do
          [] ->
            :ok

          ["operation " <> _ = operation] ->
            {:error,
             field: :operation,
             message:
               "the definition has no #{String.replace_prefix(operation, "operation ", "")}"}

          what ->
            {:error,
             field: :body, message: "#{get.(:operation)} has no " <> Enum.join(what, ", ")}
        end

      :error ->
        {:error, field: :api_definition_id, message: "names no API definition of the tenant"}
    end
  end

  defp document(changeset, tenant_id, definition_id) do
    case changeset.context do
      %{definition_document: %{} = document} ->
        {:ok, document}

      _none ->
        ApiDefinition
        |> Ash.Query.filter(id == ^definition_id)
        |> Ash.Query.select([:id, :document])
        |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
        |> case do
          {:ok, %{document: document}} ->
            {:ok, document}

          {:ok, nil} ->
            :error

          {:error, error} ->
            Logger.error(
              "Failed to read API definition #{inspect(definition_id)} of tenant " <>
                "#{inspect(tenant_id)} for an example's save check: #{inspect(error)}"
            )

            :error
        end
    end
  end
end
