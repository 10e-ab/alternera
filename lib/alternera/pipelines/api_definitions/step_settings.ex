defmodule Alternera.Pipelines.ApiDefinitions.StepSettings do
  @moduledoc """
  A step field that names an API definition (`api_definition: true` or
  `:document` in its plugin's `settings_schema/0`,
  `Alternera.Plugin.schema_field`), or several (`:documents`: a list
  of names, none for every definition), as the proxy serves it:

    * `resolve_settings/4`, when a pipeline is prepared
      (`Runner.Prepare`): the name is replaced with the definition, for
      `true` as the step checks against it (`ApiDefinitions.Compile`), for
      `:document` as a document that stands on its own (`document/3`). The
      setting beside it, `<key>_version` (`version_key/1`), is the step's
      own version, rarely given: a range reads the release it picks
      (`ApiDefinitions.Versions`, with release control on, for live
      traffic, among the releases the active pipeline release saw);
      `draft` the revision the traffic reads (the stored one, or the
      active release's pin, `ApiDefinitions.pinned/1`). With none, the
      step follows the definition's versions (`ApiDefinitions.ApiVersions`):
      the Draft for traffic in an environment that follows saves and
      pipeline tests, the versions a named environment's release recorded
      when it went live there (`:api_versions` in the identity), the Live
      version for live traffic. A pipeline release
      refuses `draft`, and no version where the definition has no Active
      version (`ApiDefinitions.DraftLinks`).
      Its registry schemas come from the same lookup the step's own schema
      fields use (`SchemaRegistry`). A definition saved drops the tenant's
      prepared pipelines (`ApiDefinitions.saved/1`), so the next request
      reads it again. A `:documents` field becomes `%{"definitions" =>
      [document]}`, each with its `hosts`; its version setting reads the
      newest release (`*`) when it has none, and the drafts only as
      `draft` (`documents_draft?/1`, `documents_range/1`). With every
      definition, one no release matches is left out;
    * `step_errors/3`, a pipeline's save check: the field holds a name, and
      a definition of that name exists; its version is `draft` or a range
      that one of its releases matches. An import skips the second half:
      its definitions are written before its pipelines, and a preview has
      none of them stored yet; the import itself refuses a definition it
      leaves out that a pipeline names and the tenant has not got
      (`unknown_names/2`). A name that is gone when the pipeline is
      prepared fails the step's preparation instead;
    * `used_by/2`, the stored steps that name a definition, which a delete
      or a rename of it is refused while there are any;
    * `editor_list/1`, what the step editors pick from (`api_definitions`,
      `Alternera.Plugin.Editor`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.Compile
  alias Alternera.Pipelines.ApiDefinitions.Examples
  alias Alternera.Pipelines.ApiDefinitions.OpenApi
  alias Alternera.Pipelines.ApiDefinitions.Operations
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Refs.Walk
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.Semver
  alias Alternera.SystemActor

  @doc "The keys of `module`'s settings that name an API definition."
  @spec fields(module()) :: [String.t()]
  def fields(module) do
    if function_exported?(module, :settings_schema, 0) do
      for {key, _mode} <- modes(module), do: key
    else
      []
    end
  end

  # Each such key with what it is resolved to: `true` (compiled),
  # `:document` or `:documents`.
  defp modes(module) do
    for %{key: key, api_definition: mode} <- module.settings_schema(),
        mode in [true, :document, :documents],
        do: {key, mode}
  end

  @doc """
  Whether the editor of plugin `id` lists the tenant's definitions
  (`editor_list/1`): it names one, or it has a JSON Schema setting
  (`json_schema:` in its `settings_schema/0`), whose `registry:`
  references name a definition's schemas and the version they read.
  """
  @spec lists_definitions?(term()) :: boolean()
  def lists_definitions?(id) do
    case PluginRegistry.fetch(id) do
      {:ok, module} -> fields(module) != [] or json_schema?(module)
      :error -> false
    end
  end

  defp json_schema?(module) do
    function_exported?(module, :settings_schema, 0) and
      Enum.any?(module.settings_schema(), &Map.get(&1, :json_schema))
  end

  @doc """
  `settings` with each field that names a definition replaced by the
  definition compiled (see the moduledoc), for `tenant_id`'s `source`
  traffic (`:newest` or `:live`), its registry schemas from `lookup`.
  `{:ok, settings}` or `{:error, [message]}` (logged).
  """
  @spec resolve_settings(module(), map(), map(), Closure.lookup()) ::
          {:ok, map()} | {:error, [String.t()]}
  def resolve_settings(module, settings, identity, lookup) when is_map(settings) do
    if function_exported?(module, :settings_schema, 0),
      do: resolve_fields(modes(module), settings, identity, lookup),
      else: {:ok, settings}
  end

  def resolve_settings(_module, settings, _identity, _lookup), do: {:ok, settings}

  defp resolve_fields(modes, settings, identity, lookup) do
    Enum.reduce_while(modes, {:ok, settings}, fn
      {key, :documents}, {:ok, acc} ->
        case resolve_documents(
               Map.get(acc, key),
               Map.get(acc, version_key(key)),
               identity,
               lookup
             ) do
          {:ok, documents} ->
            {:cont, {:ok, Map.put(acc, key, %{"definitions" => documents})}}

          :skip ->
            {:cont, {:ok, acc}}

          {:error, reason} ->
            Logger.warning(
              "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}): " <>
                "#{key}: #{reason}"
            )

            {:halt, {:error, ["#{key}: #{reason}"]}}
        end

      {key, mode}, {:ok, acc} ->
        resolve_field(key, mode, acc, identity, lookup)
    end)
  end

  defp resolve_field(key, mode, acc, identity, lookup) do
    case Map.get(acc, key) do
      name when is_binary(name) ->
        case resolve(name, mode, Map.get(acc, version_key(key)), identity, lookup) do
          {:ok, compiled} ->
            {:cont, {:ok, Map.put(acc, key, compiled)}}

          {:error, reason} ->
            Logger.warning(
              "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}): " <>
                "#{key} #{inspect(name)}: #{reason}"
            )

            {:halt, {:error, ["#{key}: #{reason}"]}}
        end

      # Not a name: left for the plugin to refuse.
      _other ->
        {:cont, {:ok, acc}}
    end
  end

  @doc """
  The definition `name` of `tenant_id` as a Serve API step serves it
  (`document/3`, examples included), for the stored traffic's source
  (`:newest`): its draft for `version` nil or `draft`, else the release
  the range picks. `{:ok, %{"name", "revision", "version", "base_path",
  "document"}}` or `{:error, reason}` (logged where it is read).
  """
  @spec served(String.t(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def served(tenant_id, name, version) do
    identity = %{tenant_id: tenant_id, schemas: :newest}
    resolve(name, :document, version, identity, SchemaRegistry.lookup(tenant_id, :newest))
  end

  # ---- :documents: several definitions, or all ----------------------------

  @doc """
  Whether the version setting of a `:documents` field reads the drafts:
  only `draft` itself does. None, or blank, reads the newest release
  (`*`), unlike a `:document` field, whose missing version is the draft.
  """
  @spec documents_draft?(term()) :: boolean()
  def documents_draft?(version) when is_binary(version), do: String.trim(version) == "draft"
  def documents_draft?(_version), do: false

  @doc """
  The version range a `:documents` field reads releases by: `*` (the
  newest release) for none or blank, else the range as given.
  """
  @spec documents_range(term()) :: String.t()
  def documents_range(version) when is_binary(version) do
    case String.trim(version) do
      "" -> "*"
      range -> range
    end
  end

  def documents_range(_version), do: "*"

  # The names a `:documents` field holds: none or `[]` is every definition
  # of the tenant (`:all`), a list of names those. Anything else is left
  # for the plugin to refuse.
  defp documents_names(nil), do: {:ok, :all}
  defp documents_names([]), do: {:ok, :all}

  defp documents_names(names) when is_list(names) do
    if Enum.all?(names, &(is_binary(&1) and &1 != "")), do: {:ok, Enum.uniq(names)}, else: :skip
  end

  defp documents_names(_other), do: :skip

  # `{:ok, [document]}`: each definition the field names (or all of them,
  # by name) as `document/3` writes it, with the definition's `hosts`.
  # A named definition that cannot be read fails the field; under `:all`,
  # one without a release the range picks is left out, and one that
  # cannot be read is left out and logged.
  defp resolve_documents(value, version, identity, lookup) do
    tenant_id = Map.get(identity, :tenant_id)
    source = Map.get(identity, :schemas, :live)

    with {:ok, names} <- documents_names(value),
         {:ok, definitions} <- documents_definitions(tenant_id, names) do
      if documents_draft?(version) do
        read_drafts(definitions, names, tenant_id, source, lookup)
      else
        read_releases(definitions, names, tenant_id, documents_range(version), source)
      end
    end
  end

  defp documents_definitions(nil, _names), do: {:error, "no tenant to read API definitions from"}

  defp documents_definitions(tenant_id, names) do
    case list(tenant_id) do
      {:ok, definitions} ->
        by_name = Map.new(definitions, &{&1.name, &1})

        case names do
          :all ->
            {:ok, Enum.sort_by(definitions, & &1.name)}

          names ->
            case Enum.reject(names, &Map.has_key?(by_name, &1)) do
              [] -> {:ok, Enum.map(names, &Map.fetch!(by_name, &1))}
              [name | _] -> {:error, "there is no API definition named #{name}"}
            end
        end

      # Logged by `list/1`.
      :error ->
        {:error, "the API definitions could not be read"}
    end
  end

  defp read_drafts(definitions, names, tenant_id, source, lookup) do
    collect(definitions, names, fn definition ->
      # Under all, one made since the active release went live is left out
      # as an unreleased one is, without a warning on every preparation.
      with {:ok, revision} <- draft_revision(definition, source, names),
           {:ok, revision} <- with_examples(:document, revision, tenant_id, definition, source) do
        own = fn -> ApiDefinitions.schema_names(tenant_id, definition.namespace) end

        revision
        |> Map.put(:name, definition.name)
        |> with_own_schemas(definition.namespace, own)
        |> then(&read(:document, &1, definition, lookup))
      end
    end)
  end

  defp read_releases(definitions, names, tenant_id, range, source) do
    with :ok <- valid_range(range),
         {:ok, entries} <- releases_index(tenant_id),
         {:ok, cutoff} <- releases_cutoff(tenant_id, source) do
      collect(definitions, names, fn definition ->
        case Versions.pick(entries, {:definition, definition.id}, range, cutoff) do
          {:ok, entry} ->
            with {:ok, release} <- Versions.fetch(tenant_id, entry.id) do
              own = fn -> owned(Map.keys(release.schemas || %{}), definition.namespace) end

              %{
                name: definition.name,
                revision: release.revision,
                version: release.version,
                base_path: release.base_path,
                document: release.document,
                examples: ApiExamples.from_release(release.examples)
              }
              |> with_own_schemas(definition.namespace, own)
              |> then(&read(:document, &1, definition, Versions.lookup(release)))
            end

          {:error, message} ->
            if names == :all, do: :unreleased, else: {:error, message}
        end
      end)
    end
  end

  # A schema library (a document with no operations) has nothing to show
  # but the schemas under its namespace, which it does not refer to: each
  # goes in under `components.schemas` as a registry reference, by the
  # short name `OpenApi.merge/3` gives it, and the merge writes the schema
  # there. `own` gives the names: the release's pinned schemas for a
  # release, the registry's for a draft. A component the document already
  # names stays as it is. A definition with operations is left alone: it
  # shows the schemas it refers to.
  defp with_own_schemas(%{document: document} = read, namespace, own)
       when is_map(document) and is_binary(namespace) do
    with false <- ApiDefinitions.operations?(document),
         [_ | _] = names <- own.() do
      references =
        Map.new(names, &{OpenApi.component_key(&1, namespace), %{"$ref" => "registry:" <> &1}})

      components = Map.get(document, "components") || %{}
      schemas = Map.merge(references, Map.get(components, "schemas") || %{})

      %{read | document: Map.put(document, "components", Map.put(components, "schemas", schemas))}
    else
      _nothing -> read
    end
  end

  defp with_own_schemas(read, _namespace, _own), do: read

  # The names directly under `namespace` (`ApiDefinitions.namespace_of/1`).
  defp owned(names, namespace) when is_binary(namespace),
    do: names |> Enum.filter(&(ApiDefinitions.namespace_of(&1) == namespace)) |> Enum.sort()

  defp owned(_names, _namespace), do: []

  # The hosts a definition covers now: its own, or its reverse site's
  # (`ApiDefinitions.hosts/2`). A failed read (logged there) gives none, so
  # the definition is not picked by path.
  defp hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> hosts
      :error -> []
    end
  end

  defp valid_range(range) do
    case Semver.parse_range(range) do
      {:ok, _range} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  defp releases_index(tenant_id) do
    case Versions.index(tenant_id) do
      {:ok, entries} -> {:ok, entries}
      :error -> {:error, "the releases could not be read"}
    end
  end

  defp releases_cutoff(tenant_id, source) do
    case Versions.cutoff(tenant_id, source) do
      {:ok, cutoff} -> {:ok, cutoff}
      :error -> {:error, "the active release could not be read"}
    end
  end

  # Each definition read by `fun`, its hosts added. Under `:all` one with
  # no release (`:unreleased`) is left out quietly, one that fails is left
  # out and logged; a named one that fails fails them all.
  defp collect(definitions, names, fun) do
    Enum.reduce_while(definitions, {:ok, []}, fn definition, {:ok, acc} ->
      case fun.(definition) do
        {:ok, document} ->
          {:cont, {:ok, [Map.put(document, "hosts", hosts(definition)) | acc]}}

        :unreleased ->
          {:cont, {:ok, acc}}

        {:error, reason} when names == :all ->
          Logger.warning(
            "API definition #{definition.name} of tenant #{definition.tenant_id} left out " <>
              "of the documents served: #{reason}"
          )

          {:cont, {:ok, acc}}

        {:error, reason} ->
          {:halt, {:error, "API definition #{definition.name}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, documents} -> {:ok, Enum.reverse(documents)}
      error -> error
    end
  end

  @doc """
  The key of the setting beside `key` that holds the version range of the
  definition it names: `api_definition_version` for `api_definition`.
  """
  @spec version_key(String.t()) :: String.t()
  def version_key(key), do: key <> "_version"

  defp resolve(name, mode, version, identity, lookup) do
    tenant_id = Map.get(identity, :tenant_id)
    source = Map.get(identity, :schemas, :live)

    with {:ok, definition} <- by_name(tenant_id, name) do
      case read_what(definition, version, identity, source) do
        :draft ->
          with {:ok, revision} <- pinned_revision(definition, source),
               {:ok, revision} <- with_examples(mode, revision, tenant_id, definition, source) do
            read(mode, Map.put(revision, :name, name), definition, lookup)
          end

        :stored ->
          with {:ok, revision} <-
                 with_examples(mode, stored(definition), tenant_id, definition, :newest) do
            read(mode, Map.put(revision, :name, name), definition, lookup)
          end

        {:release, range, release_source} ->
          with {:ok, release} <- Versions.resolve(tenant_id, definition.id, range, release_source) do
            read_release(mode, name, release, definition)
          end
      end
    end
  end

  # What a step reads (see `ApiDefinitions.ApiVersions`): its own version
  # when it gives one (a range, or `draft`); else the version recorded
  # when a named environment's release went live there, the Draft for
  # traffic in an environment that follows saves and pipeline tests, and
  # the Live version for live traffic. A definition
  # with no such version reads what it read before versions were recorded
  # (`:draft`: the stored row, or the active release's pin).
  defp read_what(definition, version, identity, source) do
    cond do
      Semver.draft?(version) and given?(version) -> :draft
      not Semver.draft?(version) -> {:release, version, source}
      true -> followed(definition, identity, source)
    end
  end

  defp given?(version), do: is_binary(version) and String.trim(version) != ""

  defp followed(definition, identity, :newest) do
    case Map.get(identity, :api_versions) do
      %{} = versions -> exact(versions, definition, :stored)
      nil -> :stored
    end
  end

  # The list's versions when its builder read them once for it
  # (`:api_versions` in the identity, `Engine`), else read here: those
  # live traffic reads, or those an environment's release recorded.
  defp followed(definition, identity, source) do
    versions =
      case {Map.fetch(identity, :api_versions), source} do
        {{:ok, versions}, _source} -> {:ok, versions}
        {:error, {:release, release}} -> {:ok, release.api_versions}
        {:error, :live} -> ApiVersions.live(definition.tenant_id)
      end

    case versions do
      {:ok, %{} = versions} -> exact(versions, definition, :draft)
      {:ok, nil} -> :draft
      # Logged by `live/1`; the pin (or the stored row) stands in.
      :error -> :draft
    end
  end

  # An exact version: the release of that version whatever the cutoff.
  defp exact(versions, definition, otherwise) do
    case Map.fetch(versions, definition.id) do
      {:ok, version} when is_binary(version) -> {:release, version, :newest}
      _none -> otherwise
    end
  end

  defp read_release(mode, name, release, definition) do
    read(
      mode,
      %{
        name: name,
        revision: release.revision,
        version: release.version,
        base_path: release.base_path,
        document: release.document,
        examples: if(mode == :document, do: ApiExamples.from_release(release.examples), else: [])
      },
      definition,
      Versions.lookup(release)
    )
  end

  # A served document carries the definition's examples as the traffic
  # reads them (`ApiExamples.for_traffic/3`); a compiled one has no use
  # for them.
  defp with_examples(:document, revision, tenant_id, definition, source) do
    case ApiExamples.for_traffic(tenant_id, definition.id, source) do
      {:ok, examples} -> {:ok, Map.put(revision, :examples, examples)}
      :error -> {:error, "the examples of API definition #{definition.name} could not be read"}
    end
  end

  defp with_examples(_mode, revision, _tenant_id, _definition, _source), do: {:ok, revision}

  # A `true` field gets the definition compiled, a `:document` one the
  # document that stands on its own.
  defp read(true, revision, _definition, lookup), do: Compile.compile(revision, lookup)

  defp read(:document, revision, definition, lookup),
    do: document(revision, definition.namespace, lookup)

  @doc """
  The definition `name` at `revision` with `document` and `base_path` as
  a document that stands on its own, for a step that serves it: every
  registry schema it reaches under `components.schemas`
  (`OpenApi.merge/3`, a schema under `namespace` by its short name), the
  `examples` the read carries (`[%{operation, key, body}]`, none when it
  has none) written in as Example Objects (`Examples.expand/2`), and
  `servers` the base path when the document gives none: `{:ok,
  %{"name", "revision", "version", "base_path", "document"}}` (`version`
  the release's, nil for a draft), or `{:error, reason}` for a registry
  schema `lookup` cannot find.

  A map has no key order, and an operation's named examples have one, the
  order the read's examples come in: each `examples` map that holds two
  or more of them is a `Jason.OrderedObject` in that order
  (`Examples.in_order/2` of `Examples.order/2`), which Jason and
  `YamlSource.write/1` write as it stands. The step that serves the
  document so needs no code for the order.
  """
  @spec document(map(), String.t(), Closure.lookup()) :: {:ok, map()} | {:error, String.t()}
  def document(
        %{name: name, revision: revision, base_path: base_path, document: document} = read,
        namespace,
        lookup
      )
      when is_map(document) do
    case OpenApi.merge(document, namespace, lookup) do
      {merged, []} ->
        # A detached example is left out (`Examples.expand/2`).
        examples = Map.get(read, :examples, [])
        {merged, _detached} = Examples.expand(merged, examples)

        merged =
          if base_path && not Map.has_key?(merged, "servers"),
            do: Map.put(merged, "servers", [%{"url" => base_path}]),
            else: merged

        {:ok,
         %{
           "name" => name,
           "revision" => revision,
           "version" => Map.get(read, :version),
           "base_path" => base_path,
           "document" => Examples.in_order(merged, Examples.order(merged, examples))
         }}

      {_merged, missing} ->
        {:error,
         "API definition #{name} refers to schemas there are none of: " <>
           Enum.join(Enum.sort(missing), ", ")}
    end
  end

  def document(%{name: name}, _namespace, _lookup),
    do: {:error, "API definition #{name} has no document"}

  defp by_name(nil, name), do: {:error, "no tenant to read API definition #{name} from"}

  defp by_name(tenant_id, name) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id and name == ^name)
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, %ApiDefinition{} = definition} ->
        {:ok, definition}

      {:ok, nil} ->
        {:error, "there is no API definition named #{name}"}

      {:error, error} ->
        ReadFailures.note("API definition", error)

        Logger.error(
          "Failed to read API definition #{inspect(name)} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, "API definition #{name} could not be read"}
    end
  end

  defp pinned_revision(definition, source) do
    case revision(definition, source) do
      {:unpinned, message} -> {:error, message}
      other -> other
    end
  end

  defp draft_revision(definition, source, :all) do
    case revision(definition, source) do
      {:unpinned, _message} -> :unreleased
      other -> other
    end
  end

  defp draft_revision(definition, source, _names), do: pinned_revision(definition, source)

  defp revision(definition, :newest), do: {:ok, stored(definition)}

  defp revision(definition, source) do
    case pins(definition, source) do
      {:ok, nil} ->
        {:ok, stored(definition)}

      {:ok, pins} ->
        case Map.fetch(pins, definition.id) do
          {:ok, revision} -> snapshot(definition, revision)
          :error -> {:unpinned, "API definition #{definition.name} is not in the active release"}
        end

      # Logged by `pinned/1`.
      :error ->
        {:error, "the active release could not be read"}
    end
  end

  defp pins(_definition, {:release, release}), do: {:ok, release.pinned_definitions}
  defp pins(definition, :live), do: ApiDefinitions.pinned(definition.tenant_id)

  defp stored(definition),
    do: %{
      revision: definition.revision,
      base_path: definition.base_path,
      document: definition.document
    }

  defp snapshot(definition, revision) do
    case ApiDefinitions.revision_snapshot(definition.tenant_id, definition.id, revision) do
      {:ok, snapshot} ->
        {:ok,
         %{revision: revision, base_path: snapshot["base_path"], document: snapshot["document"]}}

      # Logged by `revision_snapshot/3`.
      :error ->
        {:error, "revision #{revision} of API definition #{definition.name} could not be read"}
    end
  end

  @doc """
  The save check of a pipeline's steps that name an API definition (see
  the moduledoc): `[{section, message}]`, empty when all do.
  """
  @spec step_errors(map(), String.t() | nil, boolean()) :: [{atom(), String.t()}]
  def step_errors(lists, tenant_id, import?) do
    steps = named(lists)

    if steps == [] do
      []
    else
      {names, releases} =
        if import? or is_nil(tenant_id),
          do: {:any, :any},
          else: {names(tenant_id), releases(tenant_id)}

      for {entry, key, value, version, mode} <- steps,
          message <- named_errors(mode, key, value, version, names, releases),
          do: {entry.section, "step #{entry.label}: #{message}"}
    end
  end

  @doc """
  Each link of `lists`' steps to a definition: `{step label, key, name,
  version}`, `version` the step's own (`version_key/1`), nil when it gives
  none. A `:documents` field gives one per name it lists, or `:all` when it
  lists none, its version `*` when it gives none. A pipeline release reads
  them (`DraftLinks`).
  """
  @spec links(map()) :: [{String.t(), String.t(), String.t() | :all, term()}]
  def links(lists) do
    for {entry, key, name, version, mode} <- named(lists),
        (is_binary(name) and name != "") or name == :all,
        uniq: true,
        do: {entry.label, key, name, link_version(mode, version)}
  end

  # A `:documents` field reads the newest release (`*`) without a version
  # of its own, not the definitions' Active versions: as a link it gives
  # that range, or `draft` as it says.
  defp link_version(:documents, version),
    do: if(documents_draft?(version), do: "draft", else: documents_range(version))

  defp link_version(_mode, version), do: version

  @doc """
  A step's own version setting as read: nil for none (the step follows
  the Draft, Active and Live versions, `ApiDefinitions.ApiVersions`),
  `:draft`, or the range it gives.
  """
  @spec own_version(term()) :: nil | :draft | String.t()
  def own_version(nil), do: nil

  def own_version(version) when is_binary(version) do
    case String.trim(version) do
      "" -> nil
      "draft" -> :draft
      range -> range
    end
  end

  def own_version(_other), do: nil

  @doc """
  The definition names `lists`' steps (a pipeline's sections) name, each
  once: what a release file carries with the pipeline
  (`ExportImport.ReleaseClosure`).
  """
  @spec named_definitions(map()) :: [String.t()]
  def named_definitions(lists) do
    for {_entry, _key, name, _version, _mode} <- named(lists),
        is_binary(name) and name != "",
        uniq: true,
        do: name
  end

  @doc """
  Which of `names` `tenant_id` has no API definition of. An import that
  leaves a definition out refuses it while a pipeline it keeps names one
  (`ExportImport.Importer`). Nothing when the names cannot be read
  (logged): the step's preparation still fails on a missing one.
  """
  @spec unknown_names(String.t(), [String.t()]) :: [String.t()]
  def unknown_names(_tenant_id, []), do: []

  def unknown_names(tenant_id, names) do
    case names(tenant_id) do
      :any -> []
      known -> Enum.reject(names, &Map.has_key?(known, &1))
    end
  end

  # `{entry, key, value, version, mode}` for each field of `lists`' steps
  # that names a definition (`Refs.Walk.nodes/1` entries), `version` the
  # setting beside it (`version_key/1`). A `:documents` field gives one
  # per name it lists, or one with `:all` when it lists none.
  defp named(lists) do
    for %{node: node} = entry <- Walk.nodes(lists),
        Node.type(node) == :step,
        {:ok, module} <- [PluginRegistry.fetch(Walk.field(node, "plugin"))],
        (keys = modes(module)) != [],
        settings = Walk.fetch_settings(node),
        is_map(settings),
        {key, mode} <- keys,
        value <- values(mode, Map.get(settings, key)),
        do: {entry, key, value, Map.get(settings, version_key(key)), mode}
  end

  defp values(:documents, value) when value in [nil, []], do: [:all]
  defp values(:documents, names) when is_list(names), do: names
  defp values(_mode, value), do: [value]

  defp named_errors(:documents, key, :all, version, _names, _releases),
    do: documents_version_error(key, version)

  defp named_errors(:documents, key, name, version, names, releases) when is_binary(name) do
    with [] <- field_error(key, name, names),
         [] <- documents_version_error(key, version) do
      if documents_draft?(version),
        do: [],
        else: release_error(key, name, documents_range(version), names, releases)
    end
  end

  defp named_errors(:documents, key, _value, _version, _names, _releases),
    do: ["#{key}: list the names of API definitions, or none for all of them"]

  defp named_errors(_mode, key, value, version, names, releases),
    do: field_error(key, value, names) ++ version_error(key, value, version, names, releases)

  defp documents_version_error(key, version) do
    cond do
      documents_draft?(version) ->
        []

      not (is_binary(version) or is_nil(version)) ->
        ["#{version_key(key)}: a version range (^1.4) or draft"]

      true ->
        case Semver.parse_range(documents_range(version)) do
          {:ok, _range} -> []
          {:error, message} -> ["#{version_key(key)}: #{message}"]
        end
    end
  end

  @doc """
  The steps of `tenant_id`'s stored pipelines that name the definition
  `name`, as `"<pipeline> (step <step>)"`: `{:ok, uses}` or `:error`
  (logged). A pipeline whose released revision is not its stored one
  counts that revision's steps too, as `"<pipeline> (released, step
  <step>)"`: live traffic runs it, and a step whose definition is gone
  cannot be prepared and fails the request. A delete or a rename of the
  definition is refused while there are any (`ApiDefinitions.NotInUse`).
  """
  @spec used_by(String.t(), String.t()) :: {:ok, [String.t()]} | :error
  def used_by(tenant_id, name) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name, :revision, :released_revision | Flow.keys()])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        uses =
          for pipeline <- Enum.sort_by(pipelines, & &1.name),
              {where, lists} <- [
                {"", Flow.sections(pipeline)} | released_lists(tenant_id, pipeline)
              ],
              {entry, _key, ^name, _version, _mode} <- named(lists),
              uniq: true,
              do: "#{pipeline.name} (#{where}step #{entry.label})"

        {:ok, uses}

      {:error, error} ->
        ReadFailures.note("the pipelines", error)

        Logger.error(
          "Failed to read the pipelines of tenant #{tenant_id} for API definition " <>
            "#{inspect(name)}'s uses: #{inspect(error)}"
        )

        :error
    end
  end

  # The released revision's sections, when the release runs another
  # revision than the stored one. A revision that cannot be read is logged
  # by `Revisions.fetch/3` and adds nothing.
  defp released_lists(tenant_id, %{released_revision: released, revision: current} = pipeline)
       when is_integer(released) and released != current do
    case Revisions.fetch(tenant_id, pipeline.id, released) do
      {:ok, revision, _saved_at} -> [{"released, ", Flow.sections(revision)}]
      {:error, _reason} -> []
    end
  end

  defp released_lists(_tenant_id, _pipeline), do: []

  defp field_error(key, name, names) when is_binary(name) and name != "" do
    cond do
      names == :any -> []
      Map.has_key?(names, name) -> []
      true -> ["#{key}: there is no API definition named #{name}"]
    end
  end

  defp field_error(key, _value, _names), do: ["#{key}: name an API definition"]

  defp version_error(key, name, version, names, releases) do
    cond do
      Semver.draft?(version) ->
        []

      not is_binary(version) ->
        ["#{version_key(key)}: a version range (^1.4) or draft"]

      not Semver.valid_range?(version) ->
        {:error, message} = Semver.parse_range(version)
        ["#{version_key(key)}: #{message}"]

      true ->
        release_error(key, name, version, names, releases)
    end
  end

  # A range no release of the named definition matches; nothing to say
  # without the names and releases (an import, a failed read) or a name.
  defp release_error(key, name, version, names, releases) do
    with true <- releases != :any and names != :any,
         {:ok, id} <- Map.fetch(names, name),
         :none <- Semver.best(Map.get(releases, id, []), version) do
      ["#{version_key(key)}: no release of #{name} matches #{version}"]
    else
      _fits_or_unchecked -> []
    end
  end

  # `%{definition id => [version]}`; a failed read checks nothing (logged
  # by `Versions.index/1`), and preparing refuses a range that matches none.
  defp releases(tenant_id) do
    case Versions.index(tenant_id) do
      {:ok, entries} -> Enum.group_by(entries, & &1.api_definition_id, & &1.version)
      :error -> :any
    end
  end

  # A failed read is logged and checks nothing: the preparation still
  # refuses a name that is not there.
  defp names(tenant_id) do
    case ids_by_name(tenant_id) do
      {:ok, ids} -> ids
      {:error, _logged} -> :any
    end
  end

  @doc "The tenant's definitions' ids by name: `{:ok, map}` or `{:error, error}` (logged)."
  @spec ids_by_name(String.t()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def ids_by_name(tenant_id) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, definitions} ->
        {:ok, Map.new(definitions, &{&1.name, &1.id})}

      {:error, error} ->
        ReadFailures.note("the API definition names", error)

        Logger.error(
          "Failed to read the API definition names of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  The tenant's definitions as the step editors list them: `%{id, name,
  namespace, base_path, operations, versions, active_version}`,
  `operations` as `"GET /orders/{id}"`, `namespace` the one its schemas
  are referred to under (`registry:<namespace>/<schema>`), `versions` its
  releases highest first, `active_version` its Active version (nil when it
  has none), sorted by name. `[]` when they cannot be read (logged).
  """
  @spec editor_list(String.t() | nil) :: [map()]
  def editor_list(nil), do: []

  def editor_list(tenant_id) do
    versions =
      case Versions.index(tenant_id) do
        {:ok, entries} -> Enum.group_by(entries, & &1.api_definition_id, & &1.version)
        :error -> %{}
      end

    case list(tenant_id) do
      {:ok, definitions} ->
        definitions
        |> Enum.sort_by(& &1.name)
        |> Enum.map(fn definition ->
          %{
            id: definition.id,
            name: definition.name,
            namespace: definition.namespace,
            base_path: definition.base_path,
            operations: Enum.map(Operations.list(definition.document), & &1.key),
            versions: Semver.sort_desc(Map.get(versions, definition.id, [])),
            active_version: definition.active_version
          }
        end)

      :error ->
        []
    end
  end

  defp list(tenant_id) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, definitions} ->
        {:ok, definitions}

      {:error, error} ->
        ReadFailures.note("the API definitions", error)

        Logger.error(
          "Failed to list the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end
end
