defmodule AlterneraProxy.Pipelines.ApiDefinitions.Import do
  @moduledoc """
  Imports an OpenAPI 3.1 or 3.0 file (JSON or YAML) into a new
  `ApiDefinition` or over an existing one (a re-import).

  The file is read (`OpenApi.parse/1`), converted to 3.1 (`OpenApi.to_31/1`)
  and split (`OpenApi.split/2`): its `components.schemas` become registry
  schemas under the definition's namespace and its references point at
  them. The split is made on the text too (`SourceText.split/3`), so each
  schema and the document are saved as their part of the file, comments
  and key order kept; a part whose text could not be cut as it was (an
  anchor shared between schemas, flow style, a 3.0 schema converted) is
  written from its map, and named in the result's `rewritten`.

  The document's named examples are read out of it too
  (`Examples.extract/1`): each `examples` entry under one key across an
  operation's parameters, request body and responses makes one scenario,
  an `ApiExample` row, and the stored text has its `examples:` blocks cut
  out, comments kept (`SourceText.drop_examples/2`; written from the map,
  and named in `rewritten`, when the cut could not be made). What the file
  holds that a scenario cannot (a key on two body media types) is named in
  `example_notes`. In one transaction, as the importing user:

    * each schema of the file is created, or updated when its text differs
      from the stored one (a new revision); one whose text is the same is
      left alone. The batch lends its bodies to the save check
      (`lent_schemas`), so schemas that refer to each other, in a cycle
      too, save in any order;
    * the definition is created, or its document replaced (a new revision
      when it changed). A new one given no base path takes the path the
      file's `servers` agree on (`BasePath.from_servers/1`); a re-import
      keeps the definition's;
    * each scenario is created, or updated when its text differs, after the
      definition, its save check given the new document
      (`definition_document`).

  Anything refused rolls all of it back. A schema under the namespace, or
  an example of the definition, that the file no longer has is kept, and
  named in the result's `dropped` (`examples.dropped`), for
  the user to delete by hand once nothing uses it (a decision: a re-import
  never deletes).

  Nothing else changes: no pipeline is touched. The operations show in the
  drift report.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi
  alias AlterneraProxy.Pipelines.ApiDefinitions.SourceText
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Repo

  @max_text_bytes 4_194_304

  @type target ::
          {:new, map()}
          | {:existing, ApiDefinition.t()}

  @type result :: %{
          definition: ApiDefinition.t(),
          version: :v30 | :v31,
          created: [String.t()],
          updated: [String.t()],
          unchanged: [String.t()],
          dropped: [String.t()],
          rewritten: [String.t()],
          examples: %{
            created: [String.t()],
            updated: [String.t()],
            unchanged: [String.t()],
            dropped: [String.t()]
          },
          example_notes: [String.t()]
        }

  @doc "The largest file read, in bytes."
  @spec max_text_bytes() :: pos_integer()
  def max_text_bytes, do: @max_text_bytes

  @doc """
  Imports `text` for `tenant_id` as `actor` into `target`: `{:new, attrs}`
  (the new definition's `name`, `namespace` and hosts, as `ApiDefinition`'s
  create takes them, with string or atom keys) or `{:existing,
  definition}`. `{:ok, result}` or `{:error, messages}`, each a sentence.
  """
  @spec run(String.t(), term(), String.t(), target()) :: {:ok, result()} | {:error, [String.t()]}
  def run(tenant_id, actor, text, target) when is_binary(text) do
    with :ok <- size(text),
         {:ok, parsed} <- read(text),
         {:ok, version} <- version(parsed),
         namespace = namespace(target),
         {:ok, namespace} <- given_namespace(namespace),
         {document, schemas} = parsed |> OpenApi.to_31() |> OpenApi.split(namespace),
         :ok <- schema_names(schemas) do
      texts = SourceText.split(text, namespace, {document, schemas})
      {stripped, examples, example_notes} = Examples.extract(document)
      texts = drop_examples(texts, stripped)
      target = base_path_from_servers(target, parsed)

      with {:ok, result} <-
             transaction(tenant_id, actor, target, texts, schemas, version, examples) do
        {:ok, Map.put(result, :example_notes, example_notes)}
      end
    end
  end

  # The document's text without the named examples the import takes out
  # of it into `ApiExample`s.
  defp drop_examples(texts, stripped) do
    case SourceText.drop_examples(texts.document, stripped) do
      {text, false} ->
        %{texts | document: text}

      {text, true} ->
        %{texts | document: text, rewritten: Enum.uniq(["document" | texts.rewritten])}
    end
  end

  defp size(text) when byte_size(text) > @max_text_bytes,
    do: {:error, ["The file is #{byte_size(text)} bytes, over #{@max_text_bytes}"]}

  defp size(_text), do: :ok

  defp read(text) do
    case OpenApi.parse(text) do
      {:ok, document} -> {:ok, document}
      {:error, message} -> {:error, [upcase_first(message)]}
    end
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp version(document) do
    case OpenApi.version(document) do
      :unknown ->
        {:error, [~s(The file is not OpenAPI 3.0 or 3.1: it needs "openapi": "3.0.x" or "3.1.x")]}

      version ->
        {:ok, version}
    end
  end

  # A definition with no base path, new and given none or re-imported
  # without one, takes the one the file's `servers` agree on
  # (`BasePath.from_servers/1`). A re-import keeps a base path the
  # definition has: Download writes it as the file's servers.
  defp base_path_from_servers({:new, attrs}, parsed) do
    if BasePath.normalize(attrs[:base_path] || attrs["base_path"]) do
      {:new, attrs}
    else
      {:new,
       attrs |> Map.delete("base_path") |> Map.put(:base_path, BasePath.from_servers(parsed))}
    end
  end

  defp base_path_from_servers({:existing, %{base_path: nil} = definition}, parsed) do
    case BasePath.from_servers(parsed) do
      nil -> {:existing, definition, %{}}
      base_path -> {:existing, definition, %{base_path: base_path}}
    end
  end

  defp base_path_from_servers({:existing, definition}, _parsed),
    do: {:existing, definition, %{}}

  defp namespace({:existing, definition}), do: definition.namespace
  defp namespace({:existing, definition, _attrs}), do: definition.namespace
  defp namespace({:new, attrs}), do: attrs[:namespace] || attrs["namespace"]

  # A new definition without one was refused with the format rule, which
  # reads as if the name given were wrong when none was given.
  defp given_namespace(namespace) when namespace in [nil, ""],
    do:
      {:error,
       [
         "Namespace: a new definition needs one, the registry namespace its schemas go under (orders, shop/orders)"
       ]}

  defp given_namespace(namespace) do
    if Closure.valid_name?(namespace),
      do: {:ok, namespace},
      else:
        {:error,
         [
           "Namespace: use letters, digits, _, . and -, with / between levels (orders, shop/orders)"
         ]}
  end

  defp schema_names(schemas) do
    case Enum.reject(Map.keys(schemas), &Closure.valid_name?/1) do
      [] ->
        :ok

      bad ->
        {:error,
         Enum.map(bad, &"Schema #{&1}: a component name takes letters, digits, _, . and - only")}
    end
  end

  defp transaction(tenant_id, actor, target, texts, schemas, version, examples) do
    opts = [actor: actor, tenant: tenant_id]

    Repo.transaction(fn ->
      with {:ok, stored} <- stored_schemas(tenant_id, namespace(target), opts),
           {:ok, written} <- write_schemas(tenant_id, schemas, texts.schemas, stored, opts),
           {:ok, definition} <- write_definition(tenant_id, target, texts.document, opts),
           {:ok, examples} <- write_examples(tenant_id, definition, examples, opts) do
        Map.merge(written, %{
          definition: definition,
          examples: examples,
          version: version,
          rewritten: texts.rewritten,
          dropped: stored |> Map.keys() |> Enum.reject(&Map.has_key?(schemas, &1)) |> Enum.sort()
        })
      else
        {:error, messages} -> Repo.rollback(messages)
      end
    end)
    |> case do
      {:ok, result} ->
        {:ok, result}

      {:error, messages} when is_list(messages) ->
        Logger.warning("API definition import refused: #{Enum.join(messages, "; ")}")
        {:error, messages}

      # A refused write inside the transaction rolls it back from Ash, with
      # its changeset.
      {:error, %Ash.Changeset{} = changeset} ->
        message = refused_text(changeset)
        Logger.warning("API definition import refused: #{message}")
        {:error, [message]}

      {:error, error} ->
        Logger.error("API definition import failed: #{inspect(error)}")
        {:error, ["The import failed: #{inspect(error)}"]}
    end
  end

  # The tenant's schemas under `namespace/`, by name.
  defp stored_schemas(tenant_id, namespace, opts) do
    prefix = namespace <> "/"

    Schema
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.read(opts)
    |> case do
      {:ok, schemas} ->
        {:ok, for(s <- schemas, String.starts_with?(s.name, prefix), into: %{}, do: {s.name, s})}

      {:error, error} ->
        Logger.error("Failed to read the schemas of tenant #{tenant_id}: #{inspect(error)}")
        {:error, ["The tenant's schemas could not be read"]}
    end
  end

  defp write_schemas(tenant_id, schemas, sources, stored, opts) do
    # The import creates the definition itself, after its schemas.
    opts = Keyword.put(opts, :context, %{lent_schemas: schemas, definition_follows: true})
    acc = %{created: [], updated: [], unchanged: []}

    schemas
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, acc}, fn {name, body}, {:ok, acc} ->
      source = Map.fetch!(sources, name)

      case write_schema(tenant_id, name, {body, source}, Map.get(stored, name), opts) do
        {:ok, kind} -> {:cont, {:ok, Map.update!(acc, kind, &[name | &1])}}
        {:error, message} -> {:halt, {:error, [message]}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Map.new(acc, fn {kind, names} -> {kind, Enum.reverse(names)} end)}
      error -> error
    end
  end

  defp write_schema(tenant_id, name, {_body, source}, nil, opts) do
    %{tenant_id: tenant_id, name: name, source: source}
    |> Schema.create(opts)
    |> written(name, :created)
  end

  defp write_schema(
         _tenant_id,
         _name,
         {body, source},
         %Schema{body: body, source: source},
         _opts
       ),
       do: {:ok, :unchanged}

  defp write_schema(_tenant_id, name, {_body, source}, schema, opts) do
    schema
    |> Schema.update(%{source: source}, opts)
    |> written(name, :updated)
  end

  defp written({:ok, _schema}, _name, kind), do: {:ok, kind}

  defp written({:error, error}, name, _kind),
    do: {:error, "Schema #{name}: #{error_text(error)}"}

  defp write_definition(tenant_id, {:new, attrs}, source, opts) do
    attrs
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.merge(%{"tenant_id" => tenant_id, "source" => source})
    |> ApiDefinition.create(opts)
    |> definition_written()
  end

  defp write_definition(_tenant_id, {:existing, definition, attrs}, source, opts) do
    definition
    |> ApiDefinition.update(Map.put(attrs, :source, source), opts)
    |> definition_written()
  end

  defp definition_written({:ok, definition}), do: {:ok, definition}

  defp definition_written({:error, error}),
    do: {:error, ["The definition: #{error_text(error)}"]}

  # Each example of the file created, updated when its body differs, or
  # left; one the definition has that the file no longer does is kept and
  # named (an import never deletes), as for schemas.
  defp write_examples(tenant_id, definition, examples, opts) do
    with {:ok, stored} <- stored_examples(tenant_id, definition, opts) do
      context = %{definition_document: definition.document}
      acc = %{created: [], updated: [], unchanged: []}
      # A new example is placed here, after the operation's stored ones in
      # the file's order: `ApiExamples.LandLast` then reads nothing.
      next = ApiExamples.next_positions(Map.values(stored))

      examples
      |> Enum.reduce_while({:ok, acc, next}, fn example, {:ok, acc, next} ->
        label = label(example)
        row = Map.get(stored, {example.operation, example.key})

        {context, next} =
          if row do
            {context, next}
          else
            {position, next} = ApiExamples.place(next, example.operation)
            {Map.put(context, :example_position, position), next}
          end

        opts = Keyword.put(opts, :context, context)

        case write_example(tenant_id, definition, example, row, opts) do
          {:ok, kind} -> {:cont, {:ok, Map.update!(acc, kind, &[label | &1]), next}}
          {:error, message} -> {:halt, {:error, [message]}}
        end
      end)
      |> case do
        {:ok, acc, _next} ->
          in_file = MapSet.new(examples, &{&1.operation, &1.key})

          dropped =
            for {pair, row} <- stored, not MapSet.member?(in_file, pair), do: label(row)

          {:ok,
           acc
           |> Map.new(fn {kind, labels} -> {kind, Enum.reverse(labels)} end)
           |> Map.put(:dropped, Enum.sort(dropped))}

        error ->
          error
      end
    end
  end

  defp stored_examples(tenant_id, definition, opts) do
    ApiExample
    |> Ash.Query.filter(tenant_id == ^tenant_id and api_definition_id == ^definition.id)
    |> Ash.read(opts)
    |> case do
      {:ok, rows} ->
        {:ok, Map.new(rows, &{{&1.operation, &1.key}, &1})}

      {:error, error} ->
        Logger.error(
          "Failed to read the examples of API definition #{definition.id}: #{inspect(error)}"
        )

        {:error, ["The definition's examples could not be read"]}
    end
  end

  defp write_example(tenant_id, definition, example, nil, opts) do
    %{
      tenant_id: tenant_id,
      api_definition_id: definition.id,
      operation: example.operation,
      key: example.key,
      body: example.body
    }
    |> ApiExample.create(opts)
    |> example_written(example, :created)
  end

  defp write_example(_tenant_id, _definition, %{body: body}, %ApiExample{body: body}, _opts),
    do: {:ok, :unchanged}

  defp write_example(_tenant_id, _definition, example, row, opts) do
    row
    |> ApiExample.update(%{body: example.body}, opts)
    |> example_written(example, :updated)
  end

  defp example_written({:ok, _row}, _example, kind), do: {:ok, kind}

  defp example_written({:error, error}, example, _kind),
    do: {:error, "Example #{label(example)}: #{error_text(error)}"}

  defp label(%{operation: operation, key: key}), do: "#{operation} #{key}"

  defp refused_text(%Ash.Changeset{resource: ApiExample} = changeset),
    do:
      "Example #{Ash.Changeset.get_attribute(changeset, :operation)} " <>
        "#{Ash.Changeset.get_attribute(changeset, :key)}: #{error_text(changeset)}"

  defp refused_text(%Ash.Changeset{resource: Schema} = changeset),
    do: "Schema #{Ash.Changeset.get_attribute(changeset, :name)}: #{error_text(changeset)}"

  defp refused_text(changeset), do: "The definition: #{error_text(changeset)}"

  @doc false
  # One line per Ash error: the field and its message.
  def error_text(%{errors: [_ | _] = errors}),
    do: Enum.map_join(errors, "; ", &error_text/1)

  def error_text(%{field: field, message: message}) when not is_nil(field) and is_binary(message),
    do: "#{field} #{message}"

  def error_text(error) when is_exception(error), do: Exception.message(error)
  def error_text(error), do: inspect(error)
end
