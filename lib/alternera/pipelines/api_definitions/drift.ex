defmodule Alternera.Pipelines.ApiDefinitions.Drift do
  @moduledoc """
  The drift report of an API definition: per operation, which pipelines
  handle it (`ApiDefinitions.Links`) and each fact on which the definition
  and the pipelines disagree: the endpoint for every fact but the bodies,
  the whole chain for those. Read-only: nothing here changes a
  pipeline or the definition; `ApiDefinitions.DriftFix` makes the fixes
  from the report, the Answers and Parameters facts' `findings` included
  (every other fact's are nil).

  Two sides can be compared (`side:`):

    * `:saved` (the default): the stored definition against the stored
      (candidate) pipelines, what the editors show;
    * `:live`: what release control serves, the active release's revision
      of the definition (`ApiDefinitions.pinned/1`, the stored one without
      release control or a pin) against the released pipelines
      (`Releases.served/2`).

  The facts, for an operation with an endpoint:

    * `:path_params`: the operation's `in: path` names against the
      endpoint's template variables;
    * `:request_body`, `:responses`: the JSON schema of the request body,
      and of each response status, against the chain's body contract
      (`ApiDefinitions.Contract.chain_sides/1`): the check nearest the
      client on that side, in the endpoint or in a pipeline wrapped around
      it, unless a pipeline between it and the client changes the body;
      the note names the pipeline when it is not the endpoint, and a
      Validate JSON that is not the contract is said why;
    * `:name`: the `operationId` against the pipeline's name, and
      `:summary` against its description, each only when the definition
      states one;
    * `:security`: the scopes the operation's security requirements name
      against the pipeline's access scopes; it can only be applied to the
      definition (OpenAPI's any-of sets, sign-in methods per site and client
      conditions have no pipeline form); not compared for an API that
      checks access (`access_check`), which decides the scopes itself;
    * `:answers`: the statuses, content types and literal bodies the
      chain's own Respond and Fail steps can answer with against the
      operation's `responses` (`ApiDefinitions.Answers`);
    * `:parameters`: the query parameters and request headers the chain's
      steps read against the ones the operation declares
      (`ApiDefinitions.Parameters`).

  The last two are one-directional: what the chain can answer or reads
  and the definition does not state is drift; what the definition states
  and no step answers or reads is not, since the upstream may, and is
  only a line of the fact's note.

  A fact is `:same`, `:differs`, `:definition_only` or `:pipeline_only`.
  A body or the responses that the chain's Validate API definition step
  checks against this definition (`Contract`'s `{:definition, name}`) are
  `:same`, whatever the definition says; against another definition,
  `:differs`, its note naming that one. Either way a body or responses
  this definition does not state is no fact.
  Two schemas are the same when they are equal as JSON once each
  `registry:` reference is read as the schema it names
  (`ApiDefinitions.SchemaRefs`): `registry:common/Address` in a definition
  that lists `common: ^2.1` under `x-alternera-dependencies` is the same
  as a pipeline's `registry:common/Address@^2.1`, or `@2.1.0` when that is
  the release the range picks. The fact still shows each side as written.

  With a base path (`ApiDefinition.base_path`, the released revision's on
  the live side) each operation is tried at the base path followed by its
  path (`ApiDefinitions.BasePath.join/2`).

  `undocumented` lists the pipelines under the definition's hosts, and
  under its base path when it has one (`BasePath.under?/2`), that no
  operation's chain reaches, less those that serve the definition (a
  Serve API definition step that names it). On the saved side, `addable` says for each
  of them what adding it to the document would do
  (`ApiDefinitions.AddPipeline.check/4`): `:ok`, or `{:skip, reason}`.
  """

  alias Alternera.HostPattern
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.AddPipeline
  alias Alternera.Pipelines.ApiDefinitions.Answers
  alias Alternera.Pipelines.ApiDefinitions.BasePath
  alias Alternera.Pipelines.ApiDefinitions.Contract
  alias Alternera.Pipelines.ApiDefinitions.Links
  alias Alternera.Pipelines.ApiDefinitions.Operations
  alias Alternera.Pipelines.ApiDefinitions.Parameters
  alias Alternera.Pipelines.ApiDefinitions.SchemaRefs
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Refs.Walk
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SiteUpstream

  @type status :: :same | :differs | :definition_only | :pipeline_only
  @type fact :: %{
          fact: atom(),
          label: String.t(),
          definition: term(),
          pipeline: term(),
          status: status(),
          note: String.t() | nil,
          to_definition_only: boolean(),
          findings: map() | nil
        }

  @doc """
  The report of `definition` (an `ApiDefinition`): `{:ok, report}` or
  `{:error, message}` (logged).
  """
  @spec report(map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def report(definition, opts \\ []) do
    side = Keyword.get(opts, :side, :saved)
    tenant_id = definition.tenant_id

    with {:ok, hosts} <- hosts(definition),
         {:ok, document, revision, base_path} <- side_document(definition, side),
         {:ok, pipelines} <- pipelines(tenant_id, side) do
      {:ok, build(definition, side, {hosts, base_path}, document, revision, pipelines)}
    end
  end

  defp hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> {:ok, hosts}
      :error -> {:error, "The hosts of its reverse site could not be read"}
    end
  end

  @doc """
  The document `side` reads of `definition`: `{:ok, document, revision,
  base_path}`, the stored one for `:saved`; for `:live` the active
  release's pinned revision (the stored one without release control), or
  all nil for a definition made after the active release.
  """
  @spec side_document(map(), :saved | :live) ::
          {:ok, map() | nil, pos_integer() | nil, String.t() | nil}
  def side_document(definition, :saved),
    do: {:ok, definition.document, definition.revision, definition.base_path}

  def side_document(definition, :live) do
    with {:ok, pins} when is_map(pins) <- ApiDefinitions.pinned(definition.tenant_id),
         {:ok, revision} <- Map.fetch(pins, definition.id),
         {:ok, snapshot} <-
           ApiDefinitions.revision_snapshot(definition.tenant_id, definition.id, revision) do
      {:ok, snapshot["document"], revision, snapshot["base_path"]}
    else
      {:ok, nil} -> {:ok, definition.document, definition.revision, definition.base_path}
      # Made after the active release: it has no released revision yet.
      :error -> {:ok, nil, nil, nil}
    end
  end

  defp pipelines(tenant_id, side) do
    case Releases.served(tenant_id, if(side == :live, do: :live, else: :saved)) do
      {:ok, pipelines, _unreadable} -> {:ok, pipelines}
      :error -> {:error, "The pipelines could not be read"}
    end
  end

  defp build(definition, side, {hosts, base_path}, document, revision, pipelines) do
    host = Links.request_host(hosts)
    contracts = Map.new(pipelines, &{&1.id, Contract.of(&1)})
    operations = if document, do: Operations.list(document), else: []

    # The request goes to the base path's path; the row shows the
    # operation as the document writes it.
    links =
      Enum.map(operations, fn operation ->
        request_operation = %{operation | path: BasePath.join(base_path, operation.path)}

        {operation,
         Links.link(request_operation, host, pipelines, contracts, definition.tenant_id)}
      end)

    # What each chain's steps answer and read, once per chain: most
    # operations share their wrappers, many their whole chain.
    walked =
      for {_operation, %{endpoint: %{}} = link} <- links,
          ids = Enum.map(link.chain, & &1.id),
          into: %{},
          do: {ids, {Answers.of_chain(link.chain), Parameters.of_chain(link.chain)}}

    lookup = schema_lookup(definition.tenant_id, side, walked)
    same? = SchemaRefs.comparer(definition.tenant_id, document, side)

    seen = %{
      walked: walked,
      contracts: contracts,
      document: document,
      lookup: lookup,
      name: definition.name,
      same?: same?,
      # An API that checks access decides its operations' scopes itself
      # (`ApiDefinitions.Access`): its pipelines' access scopes are not
      # compared with them.
      access_check?: Map.get(definition, :access_check) == true
    }

    rows = Enum.map(links, fn {operation, link} -> row(operation, link, seen) end)

    reached = for row <- rows, pipeline <- row.link.chain, into: MapSet.new(), do: pipeline.id

    undocumented =
      Enum.filter(pipelines, fn pipeline ->
        not MapSet.member?(reached, pipeline.id) and not Private.private?(pipeline) and
          under?(pipeline, hosts) and BasePath.under?(pipeline, base_path) and
          not serves?(pipeline, definition.name)
      end)

    %{
      side: side,
      revision: revision,
      released?: side == :live and not is_nil(document),
      hosts: hosts,
      base_path: base_path,
      request_host: host,
      operations: rows,
      undocumented: undocumented,
      addable: addable(side, document, undocumented, contracts, {hosts, base_path})
    }
  end

  # One operation's row: its link and, when an endpoint answers it, its facts.
  defp row(operation, link, seen) do
    facts =
      case link.endpoint do
        nil ->
          []

        endpoint ->
          {answers, reads} = Map.fetch!(seen.walked, Enum.map(link.chain, & &1.id))

          facts(
            operation,
            Map.fetch!(seen.contracts, endpoint.id),
            Contract.chain_sides(link.chain),
            endpoint,
            {seen.name, seen.same?},
            seen.access_check?
          ) ++
            Enum.reject(
              [
                Answers.fact(operation, answers, seen.document, endpoint, seen.lookup),
                Parameters.fact(operation, reads, endpoint)
              ],
              &is_nil/1
            )
      end

    %{
      operation: operation,
      link: link,
      facts: facts,
      drift?: link.kind == :not_implemented or Enum.any?(facts, &(&1.status != :same))
    }
  end

  # The registry a response schema refers to, as the side's steps read it,
  # read at once (`SchemaRegistry.snapshot/2`), and only when an answer
  # has a literal body to check against a schema.
  defp schema_lookup(tenant_id, side, walked) do
    if Enum.any?(walked, fn {_ids, {answers, _reads}} -> Answers.checks_body?(answers) end),
      do: SchemaRegistry.snapshot(tenant_id, if(side == :live, do: :live, else: :newest)),
      else: fn _name -> :error end
  end

  # A pipeline that serves this definition (a Serve API definition step
  # naming it, at a path such as /openapi.json) is not an endpoint the
  # document leaves out.
  defp serves?(pipeline, name) do
    pipeline
    |> Walk.nodes()
    |> Enum.any?(fn %{node: node} ->
      Node.type(node) == :step and Walk.field(node, "plugin") == "serve_api" and
        match?(%{"api_definition" => ^name}, Walk.fetch_settings(node))
    end)
  end

  # What Add to the definition would do with each undocumented pipeline
  # (`AddPipeline.check/4`): `:ok`, or `{:skip, reason}`. Only the saved
  # definition is edited, so the live side offers nothing.
  defp addable(:saved, document, undocumented, contracts, scope) do
    Map.new(undocumented, fn pipeline ->
      case AddPipeline.check(document, pipeline, Map.fetch!(contracts, pipeline.id), scope) do
        {:ok, _additions} -> {pipeline.id, :ok}
        {:skip, reason} -> {pipeline.id, {:skip, reason}}
      end
    end)
  end

  defp addable(:live, _document, _undocumented, _contracts, _scope), do: %{}

  @doc "Whether `pipeline` matches a request to one of `hosts` (a `*.suffix` by a name below it)."
  @spec under?(map(), [String.t()]) :: boolean()
  def under?(pipeline, hosts) do
    Enum.any?(hosts, &HostPattern.match?(pipeline.host_pattern, SiteUpstream.probe_host(&1)))
  end

  # ---- Facts --------------------------------------------------------------------

  # The bodies come from the whole chain (`Contract.chain_sides/1`); every
  # other fact from the endpoint.
  defp facts(operation, contract, sides, endpoint, {name, same?}, access_check?) do
    {request, request_owner} = sides.request
    {response, response_owner} = sides.response

    [
      path_params(operation, contract),
      body(
        :request_body,
        "Request body",
        operation.request_schema,
        request,
        holder(request_owner, endpoint),
        name,
        same?
      ),
      responses(operation, response, holder(response_owner, endpoint), name, same?),
      text_fact(:name, "Name", operation.operation_id, contract.name),
      text_fact(:summary, "Summary", operation.summary, contract.description),
      if(access_check?, do: nil, else: security(operation, contract))
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp fact(fact, label, definition, pipeline, opts \\ []) do
    %{
      fact: fact,
      label: label,
      definition: definition,
      pipeline: pipeline,
      status: Keyword.get_lazy(opts, :status, fn -> status(definition, pipeline) end),
      note: Keyword.get(opts, :note),
      to_definition_only: Keyword.get(opts, :to_definition_only, false),
      findings: nil
    }
  end

  defp status(nil, nil), do: :same
  defp status(_definition, nil), do: :definition_only
  defp status(nil, _pipeline), do: :pipeline_only
  defp status(same, same), do: :same
  defp status(_definition, _pipeline), do: :differs

  # Two schemas' status, their `registry:` references read as the schemas
  # they name (`SchemaRefs`): written differently is not drift.
  defp schema_status(definition, pipeline, same?) do
    case status(definition, pipeline) do
      :differs -> if same?.(definition, pipeline), do: :same, else: :differs
      other -> other
    end
  end

  defp path_params(_operation, %{template: nil}), do: nil

  defp path_params(operation, contract),
    do: fact(:path_params, "Path parameters", operation.path_params, contract.path_params)

  # Whose step a note names: the endpoint's ("the pipeline's") or an outer
  # pipeline's in the chain.
  defp holder(nil, _endpoint), do: "the pipeline's"
  defp holder(%{id: id}, %{id: id}), do: "the pipeline's"
  defp holder(owner, _endpoint), do: "pipeline #{owner.name}'s"

  defp outer_note("the pipeline's"), do: nil
  defp outer_note(holder), do: "checked by #{holder} Validate JSON"

  defp body(key, label, schema, side, holder, name, same?) do
    case side do
      {:definition, ^name} ->
        if schema,
          do: fact(key, label, schema, schema, status: :same, note: checked_by_definition(holder))

      {:definition, other} ->
        if schema,
          do:
            fact(key, label, schema, nil,
              status: :differs,
              note: other_definition(holder, other)
            )

      {:contract, %{"by_status" => _}} ->
        fact(key, label, schema, nil,
          note: "#{holder} Validate JSON checks the response, not this"
        )

      {:contract, contract} ->
        fact(key, label, schema, contract,
          note: outer_note(holder),
          status: schema_status(schema, contract, same?)
        )

      {:not_contract, reason} ->
        fact(key, label, schema, nil, note: not_contract_note(holder, reason))

      :none ->
        if schema, do: fact(key, label, schema, nil), else: nil
    end
  end

  defp responses(operation, side, holder, name, same?) do
    defined = for {status, %{} = schema} <- operation.responses, into: %{}, do: {status, schema}

    case side do
      {:definition, checked} ->
        if defined != %{}, do: definition_responses(defined, checked, holder, name)

      {:contract, %{"by_status" => by_status}} ->
        fact(:responses, "Responses", empty_nil(defined), empty_nil(by_status),
          note: outer_note(holder),
          status: schema_status(empty_nil(defined), empty_nil(by_status), same?)
        )

      {:contract, schema} ->
        fact(:responses, "Responses", empty_nil(defined), %{"default" => schema},
          note: "#{holder} Validate JSON checks every status against one schema",
          status: schema_status(empty_nil(defined), %{"default" => schema}, same?)
        )

      {:not_contract, reason} ->
        fact(:responses, "Responses", empty_nil(defined), nil,
          note: not_contract_note(holder, reason)
        )

      :none ->
        if defined != %{}, do: fact(:responses, "Responses", defined, nil), else: nil
    end
  end

  defp definition_responses(defined, name, holder, name),
    do:
      fact(:responses, "Responses", defined, defined,
        status: :same,
        note: checked_by_definition(holder)
      )

  defp definition_responses(defined, other, holder, _name),
    do:
      fact(:responses, "Responses", defined, nil,
        status: :differs,
        note: other_definition(holder, other)
      )

  defp checked_by_definition(holder),
    do: "#{holder} Validate API definition step checks it against this definition"

  defp other_definition(holder, name),
    do: "#{holder} Validate API definition step checks it against API definition #{name}"

  defp not_contract_note("the pipeline's", reason), do: "a Validate JSON is there, but #{reason}"

  defp not_contract_note(holder, reason),
    do: "a Validate JSON is in #{String.trim_trailing(holder, "'s")}, but #{reason}"

  defp empty_nil(map) when map == %{}, do: nil
  defp empty_nil(map), do: map

  # Only what the definition states is compared: a pipeline always has a
  # name, and a definition need not give one.
  defp text_fact(_key, _label, nil, _pipeline), do: nil

  defp text_fact(key, label, definition, pipeline),
    do: fact(key, label, definition, blank_nil(pipeline))

  defp blank_nil(text) when is_binary(text), do: if(String.trim(text) == "", do: nil, else: text)
  defp blank_nil(_text), do: nil

  defp security(operation, contract) do
    defined =
      case operation.security do
        nil -> nil
        requirements -> requirements |> Enum.flat_map(&scopes/1) |> Enum.uniq() |> Enum.sort()
      end

    scopes = contract.access_scopes |> Enum.uniq() |> Enum.sort()

    if is_nil(defined) and scopes == [] do
      nil
    else
      fact(:security, "Scopes", defined, if(scopes == [], do: nil, else: scopes),
        to_definition_only: true,
        note:
          "OpenAPI security is any-of over sets; a pipeline's access scopes are all required. " <>
            "This is applied to the definition only."
      )
    end
  end

  defp scopes(%{} = requirement),
    do: requirement |> Map.values() |> Enum.flat_map(&List.wrap/1) |> Enum.filter(&is_binary/1)

  defp scopes(_requirement), do: []
end
