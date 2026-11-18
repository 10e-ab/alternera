defmodule AlterneraProxy.Pipelines.ApiDefinitions.Validate do
  @moduledoc """
  The save check of an `ApiDefinition`:

    * a name and a namespace, the namespace a registry name
      (`SchemaRegistry.Closure.valid_name?/1`: `orders`, `shop/orders`);
    * labels as a schema's (`SchemaRegistry.Validate.check_labels/1`);
    * either a reverse site or a list of hosts, not both (neither, for a
      document with no operations: a library of schemas), each host exact
      or `*.suffix` (`HostPattern.validate_match_host/1`, which also takes
      the any-host `*`; a definition refuses it), at most
      `ApiDefinition.max_hosts/0`, none twice;
    * a base path, when there is one, of plain segments
      (`ApiDefinitions.BasePath.valid?/1`);
    * a document that is an OpenAPI 3.1 object (`openapi` 3.1.x, `info`
      with a `title` and a `version`, `paths` an object if present), within
      `ApiDefinition.max_document_bytes/0` as JSON, whose `registry:`
      references all name schemas of the tenant. A 3.0 document is
      converted on import (`ApiDefinitions.OpenApi`), not here;
    * no named examples at the positions `ApiDefinitions.Examples.extract/1`
      reads (they are `ApiExample`s) in a new document, nor new or changed
      ones in a changed document (one stored before examples were rows may
      keep its own as they are);
    * on an update, a namespace that stays while registry schemas are
      under it: the definition owns them (`ApiDefinitions.schema_names/2`).
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.DocumentRefs
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.SchemaRegistry.Validate, as: SchemaValidate

  @impl true
  def validate(changeset, _opts, _context) do
    get = &Ash.Changeset.get_attribute(changeset, &1)

    with :ok <- name(get.(:name)),
         :ok <- namespace(get.(:namespace)),
         :ok <- SchemaValidate.check_labels(get.(:labels)),
         :ok <- hosts(get.(:reverse_site_id), get.(:hosts) || [], get.(:document)),
         :ok <- base_path(get.(:base_path)),
         :ok <- document(get.(:document)),
         :ok <- no_named_examples(changeset, get.(:document)),
         :ok <- references(get.(:tenant_id), get.(:document)) do
      namespace_kept(changeset)
    end
  end

  # The definition owns the registry schemas under its namespace, so the
  # namespace cannot move away from them: they would be left without a
  # definition.
  defp namespace_kept(%{action_type: :update} = changeset) do
    old = changeset.data.namespace

    names =
      if Ash.Changeset.changing_attribute?(changeset, :namespace),
        do: ApiDefinitions.schema_names(changeset.data.tenant_id, old),
        else: []

    if names == [],
      do: :ok,
      else:
        {:error,
         field: :namespace,
         message:
           "cannot change while schemas are under #{old}: move or delete " <>
             Enum.join(Enum.take(names, 5), ", ")}
  end

  defp namespace_kept(_changeset), do: :ok

  defp base_path(path) do
    if BasePath.valid?(path),
      do: :ok,
      else:
        {:error,
         field: :base_path,
         message:
           "write a path of plain segments, without {parameters} or a query (/v1, /shop/v1)"}
  end

  defp name(name) when is_binary(name) do
    if String.trim(name) == "",
      do: {:error, field: :name, message: "is required"},
      else: :ok
  end

  defp name(_name), do: {:error, field: :name, message: "is required"}

  defp namespace(namespace) do
    if Closure.valid_name?(namespace),
      do: :ok,
      else:
        {:error,
         field: :namespace,
         message: "use letters, digits, _, . and -, with / between levels (orders, shop/orders)"}
  end

  defp hosts(site_id, hosts, _document) when is_binary(site_id) and hosts != [],
    do: {:error, field: :hosts, message: "name a reverse site or list hosts, not both"}

  defp hosts(site_id, [], _document) when is_binary(site_id), do: :ok

  # A definition with no operations (a library of schemas, `common`)
  # answers no requests, so it needs no hosts.
  defp hosts(_site_id, [], document) do
    if ApiDefinitions.operations?(document),
      do: {:error, field: :hosts, message: "name a reverse site or list at least one host"},
      else: :ok
  end

  defp hosts(_site_id, hosts, _document) do
    cond do
      length(hosts) > ApiDefinition.max_hosts() ->
        {:error, field: :hosts, message: "at most #{ApiDefinition.max_hosts()} hosts"}

      length(Enum.uniq(hosts)) != length(hosts) ->
        {:error, field: :hosts, message: "lists a host twice"}

      bad = Enum.find(hosts, &(not host?(&1))) ->
        {:error,
         field: :hosts,
         message: "#{inspect(bad)} is not a host: use an exact host or *.suffix, without a port"}

      true ->
        :ok
    end
  end

  defp host?(host) when is_binary(host),
    do: String.trim(host) not in ["", "*"] and HostPattern.validate_match_host(host) == :ok

  defp host?(_host), do: false

  defp document(document) when is_map(document) do
    with :ok <- size(document),
         :ok <- version(document["openapi"]),
         :ok <- info(document["info"]) do
      paths(document["paths"])
    end
  end

  defp document(_document), do: {:error, field: :document, message: "must be a JSON object"}

  # A scenario lives in one place, its `ApiExample`: a document saved with
  # named examples in it would hold a second copy that nothing reads. An
  # import takes them out (`Examples.extract/1`). A document stored before
  # examples were rows may still hold some: a save that leaves them as
  # they were goes through, so the rest of it stays editable.
  defp no_named_examples(changeset, document) do
    cond do
      not Examples.named_examples?(document) ->
        :ok

      changeset.action_type == :create ->
        named_examples_error()

      not Ash.Changeset.changing_attribute?(changeset, :document) ->
        :ok

      named(document) == named(changeset.data.document) ->
        :ok

      true ->
        named_examples_error()
    end
  end

  defp named(%{} = document), do: document |> Examples.extract() |> elem(1)
  defp named(_document), do: []

  defp named_examples_error,
    do:
      {:error,
       field: :document,
       message:
         "holds named examples (examples: under an operation's parameters, request " <>
           "body or responses). Examples are kept apart from the document: Re-import " <>
           "the file to move them out of it"}

  defp size(document) do
    max = ApiDefinition.max_document_bytes()

    case Jason.encode(document) do
      {:ok, json} when byte_size(json) > max ->
        {:error, field: :document, message: "is #{byte_size(json)} bytes as JSON, over #{max}"}

      {:ok, _json} ->
        :ok

      {:error, _reason} ->
        {:error, field: :document, message: "is not JSON"}
    end
  end

  defp version("3.1." <> _rest), do: :ok
  defp version("3.1"), do: :ok

  defp version("3.0" <> _rest),
    do:
      {:error,
       field: :document,
       message: "is OpenAPI 3.0; import it to convert it to 3.1, or change it to 3.1"}

  defp version(_other),
    do: {:error, field: :document, message: ~s(must say "openapi": "3.1.x")}

  defp info(%{"title" => title, "version" => version})
       when is_binary(title) and is_binary(version),
       do: :ok

  defp info(_info),
    do:
      {:error,
       field: :document, message: "needs an info object with a title and a version (text)"}

  defp paths(nil), do: :ok
  defp paths(paths) when is_map(paths), do: :ok
  defp paths(_paths), do: {:error, field: :document, message: "paths must be an object"}

  defp references(tenant_id, document) do
    with :ok <- placed_references(document) do
      stored_references(tenant_id, document)
    end
  end

  # A registry reference stands for a schema; in place of a response, a
  # parameter or another OpenAPI object nothing resolves it.
  defp placed_references(document) do
    case DocumentRefs.misplaced(document) do
      [] ->
        :ok

      misplaced ->
        listed = Enum.map_join(misplaced, ", ", fn {kind, name} -> "a #{kind} (#{name})" end)

        {:error,
         field: :document,
         message:
           "refers to the schema registry in place of " <>
             listed <>
             ": the registry holds schemas, so put the reference under the object's schema"}
    end
  end

  defp stored_references(tenant_id, document) do
    missing =
      document
      |> ApiDefinitions.document_references()
      |> Enum.reject(&match?({:ok, _body}, SchemaRegistry.newest_body(tenant_id, &1)))

    case missing do
      [] ->
        :ok

      names ->
        {:error,
         field: :document,
         message: "refers to schemas that do not exist: " <> Enum.join(names, ", ")}
    end
  end
end
