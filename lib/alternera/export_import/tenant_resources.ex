defmodule Alternera.ExportImport.TenantResources do
  @moduledoc """
  A tenant's reverse sites, environments, variables and clients in an
  export (format version 17), and its systems and dismissed hosts (format
  version 19): the documents written for them (`export/1`) and what an
  import does with a file's (`preview/4`, `apply/6`), for
  `ExportImport.Importer`.

  Every reference travels by name, never by id, since ids mean nothing in
  another tenant or install:

    * an **environment** is `name`, `description`, `color`, `settings`
      (its setting overrides, `{}` for none), `git_branch` when it has one
      (not `location`, `activate_on_arrival` or `compile_releases`, which
      describe one machine: Prod is local on its own and remote on Dev's)
      and
      `position`, its place in
      the exporting tenant's order. The import creates new
      environments in that order, after the ones the target has; an
      environment the target already holds keeps its place there, so
      `position` is never compared nor written. The tenant's built-in
      Saved environment carries `builtin: true` and matches the target's
      built-in one whatever either is named (an update renames it); no
      other environment of the file matches the target's built-in one, and
      one that would take its name is refused unless the file renames it.
    * a **variable** is its `key`, `environment` (a name, absent for a
      global one), `global`, `description` and `secret`. A plain one
      carries its `value`; a **secret carries no value**: the import takes
      it from `:secrets` (`"KEY"` for a global one, `"<environment>/KEY"`
      otherwise), keeps the stored one when the tenant has the variable,
      and refuses to create one without a value.
    * a **reverse site** is its settings and `hostnames`, with its usage
      plans, trusted issuers, server certificate and environment by name. A name this
      tenant has not got is left unset and the preview says so. The client
      CA bundle (`client_ca_pem`) is a public certificate and travels.
    * a **system** (`Landscape.ExternalSystem`) is matched by its `key`
      and carries its name, kind, description, lifecycle, criticality, its
      prose (`what_it_is`, `used_for`, `good_to_know`), `run_by`, `requires_yes` and
      `endpoints`, each a `host_pattern` with its `environment` by name
      (absent for every environment). An update makes the system's
      endpoints the file's: those the file does not list are removed. An
      endpoint that ties with another system's here refuses the system,
      naming the other one. Its `callers` travel as `%{"client" => name}` or
      `%{"site" => name}`, found by name here when the systems are written
      (after the clients and sites); one not here is left out with a
      warning, and a file without them leaves them as they are.
    * a **dismissed host** is its `host`, created when the tenant has not
      dismissed it; the tenant's other dismissed hosts stay.
    * a **person** (`Landscape.Person`, format version 21) is matched by its
      `name` and carries its fields, `stands_in` (another person by name)
      and `parts`, each a `system` by key with its `part`. An update makes
      the person's parts the file's. A login does not travel. A stands-in
      who is neither here nor earlier in the file is left unset, with a
      warning; a part in a system that is not here refuses the person.
    * a system's and a person's **picture** is a `picture` map (`kind`,
      `letters`, `icon`, `colour`, and an uploaded `image` as a data URI),
      `kind: initials` alone for the picture a record starts with. A stated
      map is written whole, so a picture taken back to initials is taken
      back on an update too; `picture: null` resets it, and a document
      without the key (a file from before pictures) leaves it as it is.
    * a **client** is matched by its `display_name` and carries its
      access settings, with its reverse sites, usage plan and environment
      by name. Its
      credentials do not travel: one created here gets a new username and,
      for password sign-in, a new password; API keys, client certificates
      and reserved addresses are made here.

  An import with an actor runs the resources' policies, so setting a site's
  or client's environment needs the `environments` licence (but for the
  built-in Saved one); one without (`write_opts/2`) writes it regardless.
  That is harmless: without the licence `Proxy.RequestEnvironment` runs a
  request only in Saved, whatever else is stored.

  The variables' group is `:tenant_variables` (its archive directory is
  `variables/`): the importer's results and preview already have a
  `:variables` key, for the variables the pipelines need.

  A record is matched by its key (an environment's and a site's name, a
  variable's environment and key, a client's display name): created
  when the tenant has none, skipped under Create only when it has one,
  Unchanged when it holds what the file says, updated otherwise (Update
  existing and Overwrite all write the same). Only the fields a document
  states are compared and written, a null included: a field it leaves out
  keeps the record's value, so a short hand-written document (the
  command-line client's `apply`) is no change when applied twice. An
  export states every field. A supplied secret equal to the stored one is
  no change either.
  A key two records of the tenant share refuses the entry. Records the
  file does not name are left alone.

  The groups are written in the order they refer to each other:
  environments, variables, reverse sites, clients, systems, dismissed
  hosts, people. The importer writes
  them before the schemas, API definitions and pipelines, which refer to
  sites and clients.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.Accounts.UsagePlan
  alias Alternera.ErrorMessage
  alias Alternera.HostPattern
  alias Alternera.Landscape.Avatar
  alias Alternera.Landscape.DismissedHost
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Matcher
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.Pictures
  alias Alternera.Landscape.SystemEndpoint
  alias Alternera.Landscape.SystemRole
  alias Alternera.Proxy.ReverseSite
  alias Alternera.SSL.ServerCertificate
  alias Alternera.Testing.Changes.NormalizeEnvironmentSettings
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Variable

  @groups [
    :environments,
    :tenant_variables,
    :reverse_sites,
    :clients,
    :systems,
    :dismissed_hosts,
    :people
  ]

  @resource_types %{
    environments: "environment",
    tenant_variables: "variable",
    reverse_sites: "reverse_site",
    clients: "client",
    systems: "system",
    dismissed_hosts: "dismissed_host",
    people: "person"
  }

  @system_fields ~w(name kind description lifecycle criticality what_it_is used_for good_to_know
                     run_by requires_yes)a
  @system_atoms ~w(kind lifecycle criticality)a

  @person_fields ~w(kind title description outside organisation email phone hours team_size
                     shared_mailbox away_from away_until what_they_decide how_to_work_with
                     good_to_know mail_waiting mail_reminder mail_conversation
                     mail_alert_decided mail_alert_told mail_alert_over mail_request_done)a
  @person_atoms ~w(kind mail_waiting mail_conversation mail_alert_decided mail_alert_told
                    mail_alert_over mail_request_done)a

  # A new secret with no value is left out rather than refusing the file:
  # the import page has no field for it, and the preview says so.
  @no_secret "it is a secret and no value was supplied for it"

  @empty_group %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}

  @site_fields ~w(enabled upstream_scheme upstream_host upstream_port host_header_policy
                  forward_headers send_traceparent send_request_start send_server_timing
                  max_concurrent_connections upstream_pool_size upstream_http2_connections
                  client_certificate client_ca_pem key_exchange_client
                  key_exchange_client_report_only sign_in sign_in_methods api_key_header
                  pass_token_upstream rate_limit_fields)a

  @site_atoms ~w(upstream_scheme host_header_policy client_certificate key_exchange_client
                 sign_in)a

  @user_fields ~w(active auth_methods auth_match groups token_scopes all_reverse_sites
                  allowed_networks test_control_headers relay_client_address
                  pipelines_may_act_as)a

  @doc "The groups, in the order an import writes them."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The archive directory of a group's entries."
  @spec directory(atom()) :: String.t()
  def directory(:tenant_variables), do: "variables"
  def directory(group) when group in @groups, do: to_string(group)

  @doc "The results an apply starts from, one group per kind."
  @spec empty_results() :: map()
  def empty_results, do: Map.new(@groups, &{&1, @empty_group})

  @doc "The preview summary of a file that carries none of these."
  @spec empty_summary() :: map()
  def empty_summary, do: Map.new(@groups, &{&1, %{create: 0, update: 0, skip: 0}})

  @doc """
  The archive entry name of a document, without the directory: an
  environment's, site's or client's name, a variable's
  `<environment>__<key>` (`_global__<key>` for a global one), made safe
  and lower-cased by the archive as every entry name is.
  """
  @spec entry_name(atom(), map()) :: String.t()
  def entry_name(:tenant_variables, doc),
    do: "#{doc["environment"] || "_global"}__#{doc["key"]}"

  def entry_name(:clients, doc), do: to_string(doc["display_name"])
  def entry_name(:systems, doc), do: to_string(doc["key"])
  def entry_name(:dismissed_hosts, doc), do: to_string(doc["host"])
  def entry_name(_group, doc), do: to_string(doc["name"])

  # ---- Export ------------------------------------------------------------------

  @doc """
  `{:ok, %{group => [document]}}` of `tenant_id`'s records, each group
  sorted by key, or `{:error, message}` (logged). The records are read
  without policies, so the caller says what its actor may have:
  `clients: false` leaves the clients out (an empty group), as
  their own read policy does for a member below test admin; every member
  may read the rest.
  """
  @spec export(String.t(), keyword()) :: {:ok, %{atom() => [map()]}} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    with {:ok, refs} <- references(tenant_id),
         {:ok, envs} <- read(Environment, tenant_id),
         {:ok, vars} <- read(Variable, tenant_id),
         {:ok, sites} <- read(ReverseSite, tenant_id, load: [:hostnames]),
         {:ok, users} <- read_clients(tenant_id, Keyword.get(opts, :clients, true)),
         {:ok, systems} <- read(ExternalSystem, tenant_id, load: [:endpoints]),
         {:ok, dismissed} <- read(DismissedHost, tenant_id),
         {:ok, people} <- read(Person, tenant_id, load: [roles: [:external_system]]) do
      env_names = Map.new(envs, &{&1.id, &1.name})
      person_names = Map.new(people, &{&1.id, &1.name})

      {:ok,
       %{
         environments: envs |> Enum.map(&environment_doc/1) |> sort(:environments),
         tenant_variables:
           vars |> Enum.map(&variable_doc(&1, env_names)) |> sort(:tenant_variables),
         reverse_sites: sites |> Enum.map(&site_doc(&1, refs)) |> sort(:reverse_sites),
         clients:
           users
           |> Enum.map(&user_doc(&1, Map.new(sites, fn s -> {s.id, s.name} end), refs))
           |> sort(:clients),
         systems: systems |> Enum.map(&system_doc(&1, env_names, refs)) |> sort(:systems),
         dismissed_hosts: dismissed |> Enum.map(&dismissed_doc/1) |> sort(:dismissed_hosts),
         people: people |> Enum.map(&person_doc(&1, person_names, refs)) |> sort(:people)
       }}
    end
  end

  defp read_clients(tenant_id, true), do: read(Client, tenant_id)
  defp read_clients(_tenant_id, false), do: {:ok, []}

  defp sort(docs, group), do: Enum.sort_by(docs, &key(group, &1))

  defp environment_doc(env) do
    %{
      "name" => env.name,
      "description" => env.description,
      "color" => env.color,
      "position" => env.position,
      "source" => to_string(env.source || :releases),
      "settings" => env.settings || %{},
      "git_branch" => env.git_branch,
      "builtin" => if(env.builtin, do: true)
    }
    |> compact()
  end

  defp variable_doc(var, env_names) do
    %{
      "key" => var.key,
      "environment" => if(var.is_global, do: nil, else: Map.get(env_names, var.environment_id)),
      "global" => var.is_global,
      "description" => var.description,
      "secret" => var.is_secret,
      "value" => if(var.is_secret, do: nil, else: var.value)
    }
    |> compact()
  end

  defp site_doc(site, refs) do
    @site_fields
    |> Map.new(&{to_string(&1), plain(Map.get(site, &1))})
    |> Map.merge(%{
      "name" => site.name,
      "hostnames" => Enum.sort(site.hostnames || []),
      "key_exchange_client" => to_string(site.key_exchange_client || :tenant),
      "server_certificate" => Map.get(refs.certificate_names, site.server_certificate_id),
      "default_usage_plan" => Map.get(refs.plan_names, site.default_usage_plan_id),
      "anonymous_usage_plan" => Map.get(refs.plan_names, site.anonymous_usage_plan_id),
      "environment" => Map.get(refs.env_names, site.environment_id),
      "trusted_issuers" =>
        site.trusted_issuer_ids
        |> List.wrap()
        |> Enum.map(&Map.get(refs.issuer_names, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort()
    })
    |> compact()
  end

  defp user_doc(user, site_names, refs) do
    @user_fields
    |> Map.new(&{to_string(&1), plain(Map.get(user, &1))})
    |> Map.merge(%{
      "display_name" => user.display_name,
      "usage_plan" => Map.get(refs.plan_names, user.usage_plan_id),
      "environment" => Map.get(refs.env_names, user.environment_id),
      "reverse_sites" =>
        user.reverse_site_ids
        |> List.wrap()
        |> Enum.map(&Map.get(site_names, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort()
    })
    |> compact()
  end

  defp system_doc(system, env_names, refs) do
    @system_fields
    |> Map.new(&{to_string(&1), plain(Map.get(system, &1))})
    |> Map.merge(%{
      "key" => system.key,
      "picture" => picture_doc(system, refs),
      "callers" => caller_docs(system.callers, refs),
      "endpoints" =>
        system.endpoints
        |> List.wrap()
        |> Enum.map(&endpoint_doc(&1, env_names))
        |> Enum.sort_by(&{&1["host_pattern"], &1["environment"] || ""})
    })
    |> compact()
  end

  # A system's clients and sites by name, clients first; one whose record
  # is gone is left out.
  defp caller_docs(callers, refs) do
    docs =
      for caller <- List.wrap(callers), doc = caller_doc(caller, refs), doc != nil, do: doc

    if docs == [],
      do: nil,
      else: Enum.sort_by(docs, &{Map.has_key?(&1, "site"), &1["client"] || &1["site"]})
  end

  defp caller_doc("client:" <> id, refs),
    do: refs.client_names |> Map.get(id) |> then(&(&1 && %{"client" => &1}))

  defp caller_doc("site:" <> id, refs),
    do: refs.site_names |> Map.get(id) |> then(&(&1 && %{"site" => &1}))

  defp caller_doc(_caller, _refs), do: nil

  defp endpoint_doc(endpoint, env_names) do
    compact(%{
      "host_pattern" => endpoint.host_pattern,
      "environment" => Map.get(env_names, endpoint.environment_id)
    })
  end

  defp dismissed_doc(dismissed), do: %{"host" => dismissed.host}

  # A system's or a person's picture: what it is, and an uploaded image as
  # a data URI. Always stated, the plain picture as `kind: initials`, so an
  # update takes a picture that went back to initials back there too.
  defp picture_doc(record, refs) do
    compact(%{
      "kind" => plain(record.picture_kind || :initials),
      "letters" => Map.get(record, :picture_letters),
      "icon" => plain(Map.get(record, :picture_icon)),
      "colour" => plain(record.picture_colour),
      "image" => record.picture_digest && Map.get(refs.pictures, record.id)
    })
  end

  defp person_doc(person, person_names, refs) do
    @person_fields
    |> Map.new(&{to_string(&1), plain(Map.get(person, &1))})
    |> Map.merge(%{
      "name" => person.name,
      "picture" => picture_doc(person, refs),
      "stands_in" => Map.get(person_names, person.stands_in_id),
      "parts" =>
        person.roles
        |> List.wrap()
        |> Enum.map(&%{"system" => &1.external_system.key, "part" => to_string(&1.part)})
        |> Enum.sort_by(& &1["system"])
    })
    |> compact()
  end

  defp plain(value) when is_atom(value) and value not in [nil, true, false], do: to_string(value)
  defp plain(%Date{} = date), do: Date.to_iso8601(date)
  defp plain(values) when is_list(values), do: Enum.map(values, &plain/1)
  defp plain(value), do: value

  # Absent rather than null or empty: the file then says only what is set.
  defp compact(doc),
    do: doc |> Enum.reject(fn {_k, v} -> v in [nil, []] end) |> Map.new()

  # ---- Keys --------------------------------------------------------------------

  @doc "The key a document is matched by within its group."
  @spec key(atom(), map()) :: term()
  def key(:tenant_variables, doc), do: {doc["environment"], doc["key"]}
  def key(:clients, doc), do: doc["display_name"]
  def key(:systems, doc), do: doc["key"]
  def key(:dismissed_hosts, doc), do: doc["host"]
  def key(_group, doc), do: doc["name"]

  @doc "A key as the preview and the results name it."
  @spec label(atom(), term()) :: String.t()
  def label(:tenant_variables, {nil, key}), do: to_string(key)
  def label(:tenant_variables, {env, key}), do: "#{env}/#{key}"
  def label(_group, key), do: to_string(key)

  # ---- Preview -----------------------------------------------------------------

  @doc """
  The preview of the file's groups (`docs`, `%{group => [document]}`)
  under `mode`: `{summary, changes, errors, warnings, secrets}`.

  `secrets` lists every secret variable the file names:
  `%{name: "env/KEY", environment:, key:, stored: boolean, supplied: boolean}`,
  `stored` when the tenant has a value for it already, `supplied` when
  `:secrets` (from `opts`) holds one. A secret the import would create
  with neither is a warning: the import leaves it out and counts it
  failed.
  """
  @spec preview(map(), String.t(), atom(), keyword()) ::
          {map(), [map()], [String.t()], [String.t()], [map()]}
  def preview(docs, tenant_id, mode, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    {docs, left_out} = readable_groups(docs, actor, tenant_id)
    secrets = trusted_secrets(Keyword.get(opts, :secrets, %{}), actor, tenant_id)

    if Enum.all?(@groups, &(Map.get(docs, &1, []) == [])) do
      {empty_summary(), [], [], left_out, []}
    else
      {summary, changes, errors, warnings, secret_items} =
        do_preview(docs, tenant_id, mode, secrets)

      {summary, changes, errors, left_out ++ warnings, secret_items}
    end
  end

  # The clients a preview compares are read without policies, and a
  # change's diff shows each stored value: for an actor who may not read
  # clients (`Accounts.Client`: tenant admins and test admins, as the
  # exports judge it) the file's clients are left out of the preview.
  defp readable_groups(docs, actor, tenant_id) do
    if Map.get(docs, :clients, []) != [] and not trusted?(actor, tenant_id) do
      Logger.warning(
        "Import preview: the file's clients are left out for an actor who may not read clients " <>
          "in tenant #{tenant_id}"
      )

      {Map.delete(docs, :clients),
       [
         "The file's clients are left out of the preview: a tenant admin or test admin reads clients."
       ]}
    else
      {docs, []}
    end
  end

  # A supplied secret is compared with the stored one (a variable whose
  # value is the same is `unchanged`), which answers "is this the secret?"
  # one guess at a time. Only an actor who may write variables (a tenant
  # admin or a test admin) supplies them; for anyone else they are dropped
  # and the variable is planned as though none was sent.
  defp trusted_secrets(secrets, _actor, _tenant_id) when secrets in [nil, %{}], do: %{}

  defp trusted_secrets(secrets, actor, tenant_id) do
    if trusted?(actor, tenant_id) do
      secrets
    else
      Logger.warning(
        "Import: secrets supplied by an actor who may not write variables in tenant " <>
          "#{tenant_id} are ignored"
      )

      %{}
    end
  end

  # No actor is an import the proxy runs itself.
  defp trusted?(nil, _tenant_id), do: true
  defp trusted?(%{system: true}, _tenant_id), do: true

  defp trusted?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :test_admin])

  defp do_preview(docs, tenant_id, mode, secrets) do
    with {:ok, stored} <- stored(tenant_id),
         {:ok, refs} <- references(tenant_id) do
      # The file's own environments and sites count as present: the import
      # writes them before what refers to them.
      refs = %{
        refs
        | env_ids: Map.merge(names_in(docs, :environments), refs.env_ids),
          site_ids: Map.merge(names_in(docs, :reverse_sites), refs.site_ids),
          client_ids:
            docs
            |> Map.get(:clients, [])
            |> Map.new(&{&1["display_name"], :in_file})
            |> Map.merge(refs.client_ids),
          system_ids:
            docs
            |> Map.get(:systems, [])
            |> Map.new(&{&1["key"], :in_file})
            |> Map.merge(refs.system_ids),
          person_ids: Map.merge(names_in(docs, :people), refs.person_ids)
      }

      results =
        Enum.map(@groups, fn group ->
          {group, plan(group, Map.get(docs, group, []), stored[group], refs, mode, secrets)}
        end)

      summary =
        Map.new(results, fn {group, plan} ->
          {group,
           %{
             create: Enum.count(plan.write, &match?({_, _, nil, _}, &1)),
             update: Enum.count(plan.write, &match?({_, _, %{}, _}, &1)),
             skip: length(plan.unchanged) + length(plan.skipped)
           }}
        end)

      changes =
        Enum.flat_map(results, fn {group, plan} ->
          Enum.map(plan.write, fn {doc, _attrs, existing, _warnings} ->
            %{
              resource_type: @resource_types[group],
              name: label(group, key(group, doc)),
              action: if(existing, do: :update, else: :create),
              diff: if(existing, do: diff(doc, existing.doc), else: %{}),
              errors: []
            }
          end)
        end)

      {unsupplied, refused} =
        results
        |> Enum.flat_map(fn {group, plan} ->
          Enum.map(plan.refused, fn {name, reason} -> {group, name, reason} end)
        end)
        |> Enum.split_with(fn {_group, _name, reason} -> reason == @no_secret end)

      errors =
        Enum.map(refused, fn {group, name, reason} ->
          "#{@resource_types[group]} #{name}: #{reason}"
        end)

      unsupplied =
        Enum.map(unsupplied, fn {_group, name, _reason} ->
          "variable #{name} is a secret and the file carries no value: it is left out " <>
            "unless a value is supplied"
        end)

      warnings =
        Enum.flat_map(results, fn {group, plan} ->
          Enum.flat_map(plan.write, fn {doc, _attrs, _existing, warnings} ->
            Enum.map(
              warnings,
              &"#{@resource_types[group]} #{label(group, key(group, doc))}: #{&1}"
            )
          end)
        end) ++ unsupplied ++ duplicate_warnings(docs)

      {summary, changes, errors, warnings, secret_items(docs, stored, secrets)}
    else
      {:error, message} -> {empty_summary(), [], [message], [], []}
    end
  end

  defp names_in(docs, group),
    do: docs |> Map.get(group, []) |> Map.new(&{&1["name"], :in_file})

  defp secret_items(docs, stored, secrets) do
    for %{"secret" => true} = doc <- Map.get(docs, :tenant_variables, []) do
      key = key(:tenant_variables, doc)
      existing = Map.get(stored.tenant_variables, key)

      %{
        name: label(:tenant_variables, key),
        environment: doc["environment"],
        key: doc["key"],
        stored: match?(%{record: %{is_secret: true}}, existing),
        supplied: Map.has_key?(secrets, label(:tenant_variables, key))
      }
    end
  end

  defp duplicate_warnings(docs) do
    for group <- @groups,
        {key, [_, _ | _]} <- docs |> Map.get(group, []) |> Enum.group_by(&key(group, &1)) do
      "#{@resource_types[group]} #{label(group, key)} is in the file more than once: " <>
        "the last one wins"
    end
  end

  # Only the fields the file states: one it leaves out keeps its value
  # (`stated/3`), so it is no change either.
  defp diff(doc, stored_doc) do
    doc
    |> Map.keys()
    |> Enum.reject(&(&1 == "value" and doc["secret"] == true))
    |> Enum.reduce(%{}, fn field, acc ->
      from = Map.get(stored_doc, field)
      to = Map.get(doc, field)
      if same?(from, to), do: acc, else: Map.put(acc, field, %{from: from, to: to})
    end)
  end

  defp same?(a, b) when is_list(a) and is_list(b), do: Enum.sort(a) == Enum.sort(b)
  defp same?(a, b), do: a == b

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's groups (`docs`) under `mode` as `actor`, counting into
  `results`, one group at a time in `groups/0` order so each finds what
  the one before wrote. `secrets` holds the secret variables' values by
  `label/2` name.
  """
  @spec apply(map(), map(), String.t(), atom(), term(), map()) :: map()
  def apply(results, docs, tenant_id, mode, actor, secrets \\ %{}) do
    secrets = trusted_secrets(secrets || %{}, actor, tenant_id)

    Enum.reduce(@groups, results, fn group, acc ->
      case Map.get(docs, group, []) do
        [] -> acc
        entries -> apply_group(acc, group, entries, tenant_id, mode, actor, secrets)
      end
    end)
  end

  defp apply_group(results, group, entries, tenant_id, mode, actor, secrets) do
    with {:ok, stored} <- stored(tenant_id),
         {:ok, refs} <- references(tenant_id) do
      refs =
        if group == :people,
          do: %{
            refs
            | person_ids: Map.merge(names_in(%{people: entries}, :people), refs.person_ids)
          },
          else: refs

      plan = plan(group, entries, stored[group], refs, mode, secrets)
      refused = Enum.map(plan.refused, fn {name, reason} -> "#{name}: #{reason}" end)

      if refused != [],
        do: Logger.warning("Import: #{group} refused: #{Enum.join(refused, "; ")}")

      results =
        update_in(results, [group], fn g ->
          %{
            g
            | unchanged: g.unchanged + length(plan.unchanged),
              skipped: g.skipped + length(plan.skipped),
              failed: g.failed + length(refused),
              errors: g.errors ++ refused
          }
        end)

      opts = write_opts(tenant_id, actor)

      plan.write
      |> Enum.reduce(results, fn {doc, attrs, existing, _warnings}, acc ->
        name = label(group, key(group, doc))

        case write(group, attrs, existing, opts) do
          {:ok, _record} ->
            count = if existing, do: :updated, else: :created
            update_in(acc, [group, count], &(&1 + 1))

          {:error, error} ->
            Logger.error(
              "Import: could not write #{@resource_types[group]} #{name} in tenant " <>
                "#{tenant_id}: #{inspect(error)}"
            )

            update_in(acc, [group], fn g ->
              %{g | failed: g.failed + 1, errors: g.errors ++ ["#{name}: #{message(error)}"]}
            end)
        end
      end)
      |> set_stands_in(group, plan.write, opts)
    else
      {:error, message} ->
        update_in(results, [group], fn g ->
          %{g | failed: g.failed + length(entries), errors: g.errors ++ [message]}
        end)
    end
  end

  # The stand-ins the file adds itself, once every person of the group is
  # written: each is looked up by name and set where it differs.
  defp set_stands_in(results, :people, writes, opts) do
    pending =
      for {_doc, %{name: name, stands_in_id: {:pending, other}}, _existing, _w} <- writes,
          do: {name, other}

    if pending == [] do
      results
    else
      case read(Person, opts[:tenant]) do
        {:ok, people} ->
          by_name = Map.new(people, &{&1.name, &1})
          Enum.reduce(pending, results, &set_stand_in(&1, &2, by_name, opts))

        {:error, message} ->
          update_in(results, [:people], fn g -> %{g | errors: g.errors ++ [message]} end)
      end
    end
  end

  defp set_stands_in(results, _group, _writes, _opts), do: results

  defp set_stand_in({name, other}, results, by_name, opts) do
    with %Person{} = person <- by_name[name],
         %Person{id: other_id} <- by_name[other],
         false <- person.stands_in_id == other_id,
         {:ok, _} <-
           person
           |> Ash.Changeset.for_update(:update, %{stands_in_id: other_id}, opts)
           |> Ash.update() do
      results
    else
      {:error, error} ->
        Logger.error("Import: could not set the stand-in of #{name}: #{inspect(error)}")

        update_in(results, [:people], fn g ->
          %{g | errors: g.errors ++ ["#{name}: stand-in #{other}: #{message(error)}"]}
        end)

      _skip ->
        results
    end
  end

  defp write_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp write_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp write(:environments, attrs, nil, opts),
    do: Environment |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()

  defp write(:tenant_variables, attrs, nil, opts),
    do: Variable |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()

  defp write(:reverse_sites, attrs, nil, opts),
    do: ReverseSite |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()

  defp write(:clients, attrs, nil, opts) do
    Client
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, opts[:tenant]), opts)
    |> Ash.create()
  end

  defp write(:systems, attrs, nil, opts),
    do: ExternalSystem |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()

  defp write(:dismissed_hosts, attrs, nil, opts),
    do: DismissedHost |> Ash.Changeset.for_create(:dismiss, attrs, opts) |> Ash.create()

  # The person, then their parts made the file's, in one transaction.
  defp write(:people, attrs, existing, opts) do
    {parts, attrs} = Map.pop(attrs, :parts)
    attrs = Map.reject(attrs, &match?({:stands_in_id, {:pending, _}}, &1))

    Alternera.Repo.transaction(fn ->
      written =
        case existing do
          nil ->
            Person |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()

          %{record: record} ->
            record |> Ash.Changeset.for_update(:update, attrs, opts) |> Ash.update()
        end

      with {:ok, person} <- written,
           :ok <- sync_parts(person, parts, opts) do
        person
      else
        {:error, error} -> Alternera.Repo.rollback(error)
      end
    end)
  end

  # The system's fields, then its endpoints made the file's, in one
  # transaction: the ones it no longer lists go before the new ones are
  # added, so an endpoint moved between two of its own patterns never ties
  # with itself.
  defp write(:systems, attrs, %{record: record}, opts) do
    {endpoints, attrs} = Map.pop(attrs, :endpoints)

    Alternera.Repo.transaction(fn ->
      with {:ok, system} <-
             record |> Ash.Changeset.for_update(:update, attrs, opts) |> Ash.update(),
           :ok <- sync_endpoints(record, endpoints, opts) do
        system
      else
        {:error, error} -> Alternera.Repo.rollback(error)
      end
    end)
  end

  defp write(group, attrs, %{record: record}, opts) do
    attrs = Map.drop(attrs, update_drops(group))
    record |> Ash.Changeset.for_update(:update, attrs, opts) |> Ash.update()
  end

  defp sync_parts(_person, nil, _opts), do: :ok

  defp sync_parts(person, wanted, opts) do
    have =
      SystemRole
      |> Ash.Query.filter(person_id == ^person.id)
      |> Ash.read!(Keyword.put(opts, :tenant, person.tenant_id))
      |> Map.new(&{&1.external_system_id, &1})

    wanted = Map.new(wanted)

    removed = for {system_id, role} <- have, not Map.has_key?(wanted, system_id), do: role

    with :ok <-
           each_ok(
             removed,
             &(&1 |> Ash.Changeset.for_destroy(:destroy, %{}, opts) |> Ash.destroy())
           ) do
      each_ok(Map.to_list(wanted), fn {system_id, part} ->
        result =
          case Map.get(have, system_id) do
            nil ->
              attrs = %{person_id: person.id, external_system_id: system_id, part: part}
              SystemRole |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create()

            %{part: ^part} = role ->
              {:ok, role}

            role ->
              role |> Ash.Changeset.for_update(:update, %{part: part}, opts) |> Ash.update()
          end

        case result do
          {:ok, _role} -> :ok
          error -> error
        end
      end)
    end
  end

  defp sync_endpoints(_system, nil, _opts), do: :ok

  # `system` as read, with its endpoints loaded.
  defp sync_endpoints(system, wanted, opts) do
    have = Map.new(system.endpoints, &{{&1.host_pattern, &1.environment_id}, &1})

    wanted =
      MapSet.new(wanted, fn endpoint ->
        {normalized_pattern(endpoint.host_pattern), endpoint.environment_id}
      end)

    removed = for {key, endpoint} <- have, not MapSet.member?(wanted, key), do: endpoint

    added =
      for {pattern, env_id} = key <- wanted, not Map.has_key?(have, key), do: {pattern, env_id}

    with :ok <- each_ok(removed, &destroy_endpoint(&1, opts)) do
      each_ok(added, fn {pattern, env_id} ->
        attrs = %{external_system_id: system.id, host_pattern: pattern, environment_id: env_id}

        case SystemEndpoint |> Ash.Changeset.for_create(:create, attrs, opts) |> Ash.create() do
          {:ok, _endpoint} -> :ok
          error -> error
        end
      end)
    end
  end

  defp destroy_endpoint(endpoint, opts) do
    endpoint |> Ash.Changeset.for_destroy(:destroy, %{}, opts) |> Ash.destroy()
  end

  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # The pattern as the endpoint stores it, so a file that spells it
  # another way (`API.erp.example.`) matches.
  defp normalized_pattern(text) do
    case Matcher.parse_endpoint(text) do
      {:ok, parsed} -> HostPattern.to_string(parsed)
      {:error, _message} -> text
    end
  end

  # What an update action does not accept.
  defp update_drops(:environments), do: [:tenant_id]
  defp update_drops(:tenant_variables), do: [:tenant_id]
  defp update_drops(:clients), do: [:tenant_id]
  defp update_drops(_group), do: []

  defp message(error) when is_exception(error), do: ErrorMessage.human(error)
  defp message(error), do: inspect(error)

  # ---- Planning ----------------------------------------------------------------

  # `%{write: [{doc, attrs, existing | nil, warnings}], unchanged: [doc],
  # skipped: [doc], refused: [{label, reason}]}`.
  defp plan(group, entries, stored, refs, mode, secrets) do
    entries
    |> in_file_order(group)
    |> Enum.reverse()
    |> Enum.uniq_by(&key(group, &1))
    |> Enum.reverse()
    |> Enum.reduce(%{write: [], unchanged: [], skipped: [], refused: []}, fn doc, acc ->
      name = label(group, key(group, doc))

      case stored_for(group, doc, stored, entries) do
        {:refuse, reason} ->
          refuse(acc, name, reason)

        :ambiguous ->
          refuse(acc, name, "two records here have that name; rename one first")

        existing ->
          plan_entry(acc, group, doc, existing, refs, mode, secrets, name)
      end
    end)
    |> Map.new(fn {k, v} -> {k, Enum.reverse(v)} end)
    |> check_hostnames(group, refs)
  end

  # Environments are written in the order the file gives (`position`, one
  # without it last), so new ones arrive in that order; the position itself
  # stays the target's, and is dropped before anything is compared. The
  # sort is stable, so a file without positions keeps its listed order.
  defp in_file_order(entries, :environments) do
    entries
    # The built-in one first: a rename of it frees its name for another.
    |> Enum.sort_by(fn doc ->
      case doc do
        %{"builtin" => true} -> {0, 0}
        %{"position" => position} when is_integer(position) -> {1, position}
        _ -> {2, 0}
      end
    end)
    |> Enum.map(&(&1 |> Map.delete("position") |> canonical_settings()))
  end

  defp in_file_order(entries, _group), do: entries

  # An environment's settings as the environment stores them
  # (`NormalizeEnvironmentSettings.read/1`), so a file that spells a value
  # another way (`"60000"`, `safe_methods`, a `default` entry) compares
  # equal to what its last import stored. Settings with an unknown key or
  # a value that cannot be read stay as written: the write refuses them,
  # naming each.
  defp canonical_settings(%{"settings" => settings} = doc) when is_map(settings) do
    case NormalizeEnvironmentSettings.read(settings) do
      {:ok, stored} -> Map.put(doc, "settings", stored)
      {:error, _message} -> doc
    end
  end

  defp canonical_settings(doc), do: doc

  defp plan_entry(acc, group, doc, existing, refs, mode, secrets, name) do
    supplied = Map.get(secrets, name)

    cond do
      not valid_key?(group, doc) ->
        refuse(acc, name, "it has no #{key_field(group)}")

      existing != nil and mode == :create_only ->
        %{acc | skipped: [doc | acc.skipped]}

      unchanged?(doc, existing, supplied) ->
        %{acc | unchanged: [doc | acc.unchanged]}

      true ->
        plan_write(acc, group, doc, existing, refs, supplied, name)
    end
  end

  defp unchanged?(_doc, nil, _supplied), do: false

  defp unchanged?(doc, existing, supplied),
    do: diff(doc, existing.doc) == %{} and stored_secret?(existing, supplied)

  defp plan_write(acc, group, doc, existing, refs, supplied, name) do
    case attrs(group, doc, existing, refs, supplied) do
      {:ok, attrs, warnings} -> %{acc | write: [{doc, attrs, existing, warnings} | acc.write]}
      {:error, reason} -> refuse(acc, name, reason)
    end
  end

  defp refuse(acc, name, reason), do: %{acc | refused: [{name, reason} | acc.refused]}

  # The stored record `doc` updates, nil for none. The file's built-in
  # environment is the target's built-in one, whatever their names; any
  # other environment never is, and takes the built-in one's name only
  # when the file renames that.
  defp stored_for(:environments, %{"builtin" => true}, stored, _entries),
    do: Map.get(stored, :builtin)

  defp stored_for(:environments, doc, stored, entries) do
    case Map.get(stored, key(:environments, doc)) do
      %{record: %{builtin: true}} ->
        if Enum.any?(entries, &(&1["builtin"] == true and &1["name"] != doc["name"])),
          do: nil,
          else: {:refuse, "the built-in Saved environment here has that name; rename one first"}

      other ->
        other
    end
  end

  defp stored_for(group, doc, stored, _entries), do: Map.get(stored, key(group, doc))

  # Hostnames are claimed across the installation, so a site moved from
  # another tenant of the same one finds its names taken; said in the
  # preview rather than first by Apply. A name another site of the file
  # gives up counts as free, and the sites are written in an order that
  # gives a name up before another site claims it; names that move round a
  # cycle (two sites swapping) have no such order and are refused.
  defp check_hostnames(plan, :reverse_sites, refs) do
    released = released_hostnames(plan.write)

    {kept, refused} =
      Enum.split_with(plan.write, fn {doc, _attrs, existing, _warnings} ->
        taken_hostname(doc, existing, Map.keys(released), refs.tenant_id) == nil
      end)

    case refused do
      [] ->
        order_by_release(plan, kept, released)

      _ ->
        reasons =
          Enum.map(refused, fn {doc, _attrs, existing, _warnings} ->
            taken = taken_hostname(doc, existing, Map.keys(released), refs.tenant_id)
            {label(:reverse_sites, doc["name"]), "hostname #{taken} is already in use"}
          end)

        # A refused site keeps its names: check the rest again without them.
        check_hostnames(
          %{plan | write: kept, refused: plan.refused ++ reasons},
          :reverse_sites,
          refs
        )
    end
  end

  defp check_hostnames(plan, _group, _refs), do: plan

  # `%{hostname => site name}`: what each written site holds now and its
  # document no longer lists.
  defp released_hostnames(writes) do
    for {%{"hostnames" => [_ | _] = wanted} = doc, _attrs, %{doc: stored}, _warnings} <- writes,
        wanted = MapSet.new(wanted, &normalize_hostname/1),
        held <- List.wrap(stored["hostnames"]),
        held = normalize_hostname(held),
        not MapSet.member?(wanted, held),
        into: %{},
        do: {held, doc["name"]}
  end

  # Writes a site that gives a name up before a site that claims it.
  defp order_by_release(plan, writes, released) when released == %{},
    do: %{plan | write: writes}

  defp order_by_release(plan, writes, released) do
    deps =
      Map.new(writes, fn {doc, _, _, _} ->
        from =
          for hostname <- List.wrap(doc["hostnames"]),
              hostname = normalize_hostname(hostname),
              {given_up, owner} <- released,
              owner != doc["name"],
              hostnames_overlap?(hostname, given_up),
              uniq: true,
              do: owner

        {doc["name"], MapSet.new(from)}
      end)

    sort_writes(plan, writes, deps, [])
  end

  defp sort_writes(plan, [], _deps, done), do: %{plan | write: Enum.reverse(done)}

  defp sort_writes(plan, writes, deps, done) do
    pending = MapSet.new(writes, fn {doc, _, _, _} -> doc["name"] end)

    {ready, waiting} =
      Enum.split_with(writes, fn {doc, _, _, _} ->
        MapSet.disjoint?(deps[doc["name"]], pending)
      end)

    if ready == [] do
      names = Enum.map_join(waiting, ", ", fn {doc, _, _, _} -> doc["name"] end)

      reasons =
        Enum.map(waiting, fn {doc, _, _, _} ->
          {label(:reverse_sites, doc["name"]),
           "its hostnames move round a cycle between sites #{names}; " <>
             "move them in two imports, through a temporary hostname"}
        end)

      %{plan | write: Enum.reverse(done), refused: plan.refused ++ reasons}
    else
      sort_writes(plan, waiting, deps, Enum.reverse(ready, done))
    end
  end

  # The overlap rule a save applies (`ManageHostnames`): the same name, or
  # a wildcard covering a name or another wildcard.
  defp hostnames_overlap?(same, same), do: true

  defp hostnames_overlap?("*." <> base1, "*." <> base2),
    do: String.ends_with?(base1, "." <> base2) or String.ends_with?(base2, "." <> base1)

  defp hostnames_overlap?("*." <> base, literal), do: String.ends_with?(literal, "." <> base)
  defp hostnames_overlap?(literal, "*." <> base), do: String.ends_with?(literal, "." <> base)
  defp hostnames_overlap?(_one, _other), do: false

  defp normalize_hostname(hostname),
    do: HostPattern.normalize(to_string(hostname)) || to_string(hostname)

  defp taken_hostname(%{"hostnames" => [_ | _] = hostnames}, existing, released, tenant_id) do
    args = %{
      hostnames: Enum.filter(hostnames, &is_binary/1),
      site_id: if(existing, do: existing.record.id),
      released: released
    }

    ReverseSite
    |> Ash.ActionInput.for_action(:taken_hostname, args, tenant: tenant_id)
    |> Ash.run_action(authorize?: false)
    |> case do
      {:ok, taken} ->
        taken

      {:error, error} ->
        # Apply checks again on save; a failed early check only loses the
        # early answer.
        Logger.warning("[TenantResources] could not check hostnames: #{inspect(error)}")
        nil
    end
  end

  defp taken_hostname(_doc, _existing, _released, _tenant_id), do: nil

  # No secret supplied, or the one the variable already stores: applying
  # the same file twice changes nothing the second time.
  defp stored_secret?(_existing, supplied) when supplied in [nil, ""], do: true

  defp stored_secret?(%{record: %Variable{is_secret: true} = record}, supplied) do
    Variable.fetch_decrypted_value(record) == {:ok, supplied}
  end

  defp stored_secret?(_existing, _supplied), do: false

  defp valid_key?(:tenant_variables, doc), do: present?(doc["key"])
  defp valid_key?(:clients, doc), do: present?(doc["display_name"])
  defp valid_key?(:systems, doc), do: present?(doc["key"])
  defp valid_key?(:dismissed_hosts, doc), do: present?(doc["host"])
  defp valid_key?(_group, doc), do: present?(doc["name"])

  defp key_field(:tenant_variables), do: "key"
  defp key_field(:clients), do: "display_name"
  defp key_field(:systems), do: "key"
  defp key_field(:dismissed_hosts), do: "host"
  defp key_field(_group), do: "name"

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # ---- Attributes --------------------------------------------------------------

  defp attrs(:environments, doc, _existing, _refs, _supplied) do
    attrs =
      stated(%{name: doc["name"]}, doc,
        description: doc["description"],
        color: doc["color"],
        source: doc["source"],
        settings: doc["settings"],
        git_branch: doc["git_branch"]
      )

    {:ok, attrs, []}
  end

  defp attrs(:tenant_variables, doc, existing, refs, supplied) do
    global = doc["global"] == true or is_nil(doc["environment"])
    # Left out, a variable stays what it is.
    secret = Map.get(doc, "secret", existing != nil and existing.record.is_secret) == true

    with {:ok, env_id} <- environment_id(doc["environment"], global, refs),
         {:ok, value} <- variable_value(doc, secret, existing, supplied) do
      attrs =
        %{key: doc["key"], is_secret: secret, is_global: global, environment_id: env_id}
        |> stated(doc, description: doc["description"])
        |> then(&if(value == :keep, do: &1, else: Map.put(&1, :value, value)))

      {:ok, attrs, []}
    end
  end

  defp attrs(:reverse_sites, doc, _existing, refs, _supplied) do
    with {:ok, fields} <- typed_fields(doc, @site_fields, @site_atoms),
         hostnames when is_list(hostnames) and hostnames != [] <- doc["hostnames"] do
      {cert, w1} = lookup(refs.certificate_ids, doc["server_certificate"], "server certificate")
      {plan, w2} = lookup(refs.plan_ids, doc["default_usage_plan"], "usage plan")
      {anon, w3} = lookup(refs.plan_ids, doc["anonymous_usage_plan"], "usage plan")
      {issuers, w4} = lookup_all(refs.issuer_ids, doc["trusted_issuers"], "trusted issuer")
      {env, w5} = lookup(refs.env_ids, doc["environment"], "environment")

      attrs =
        fields
        |> Map.merge(%{name: doc["name"], hostnames: Enum.map(hostnames, &to_string/1)})
        |> follow_tenant()
        |> stated(doc,
          server_certificate: {:server_certificate_id, cert},
          default_usage_plan: {:default_usage_plan_id, plan},
          anonymous_usage_plan: {:anonymous_usage_plan_id, anon},
          trusted_issuers: {:trusted_issuer_ids, issuers},
          environment: {:environment_id, env}
        )

      {:ok, attrs, w1 ++ w2 ++ w3 ++ w4 ++ w5}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "it has no hostnames"}
    end
  end

  defp attrs(:clients, doc, existing, refs, _supplied) do
    with {:ok, fields} <- typed_fields(doc, @user_fields, [:auth_match]) do
      fields =
        if Map.has_key?(fields, :auth_methods),
          do: Map.update!(fields, :auth_methods, &atoms/1),
          else: fields

      {plan, w1} = lookup(refs.plan_ids, doc["usage_plan"], "usage plan")
      {sites, w2} = lookup_all(refs.site_ids, doc["reverse_sites"], "reverse site")
      {env, w3} = lookup(refs.env_ids, doc["environment"], "environment")

      credentials =
        if existing,
          do: [],
          else: [
            "lands without credentials: its username, password, API keys, client " <>
              "certificates and reserved addresses are made here"
          ]

      attrs =
        fields
        |> Map.put(:display_name, doc["display_name"])
        |> stated(doc,
          usage_plan: {:usage_plan_id, plan},
          reverse_sites: {:reverse_site_ids, Enum.reject(sites, &(&1 == :in_file))},
          environment: {:environment_id, env}
        )

      {:ok, attrs, credentials ++ w1 ++ w2 ++ w3}
    end
  end

  defp attrs(:systems, doc, _existing, refs, _supplied) do
    with {:ok, fields} <- typed_fields(doc, @system_fields, @system_atoms),
         {:ok, picture_attrs} <- picture_attrs(doc, :system),
         {:ok, endpoints} <- endpoint_attrs(doc, refs),
         {:ok, callers, warnings} <- caller_attrs(doc, refs) do
      attrs = Map.put(fields, :key, doc["key"])
      attrs = if endpoints, do: Map.put(attrs, :endpoints, endpoints), else: attrs
      attrs = Map.merge(attrs, picture_attrs)
      attrs = if callers, do: Map.put(attrs, :callers, callers), else: attrs
      {:ok, attrs, warnings}
    end
  end

  defp attrs(:dismissed_hosts, doc, _existing, _refs, _supplied),
    do: {:ok, %{host: doc["host"]}, []}

  defp attrs(:people, doc, _existing, refs, _supplied) do
    with {:ok, fields} <- typed_fields(doc, @person_fields, @person_atoms),
         {:ok, picture_attrs} <- picture_attrs(doc, :person),
         {:ok, parts} <- part_attrs(doc, refs) do
      # A stand-in the file adds is set once the whole group is written
      # (`set_stands_in/3`): it may come later in the file than the person.
      {stands_in, warnings} =
        case Map.get(refs.person_ids, doc["stands_in"]) do
          :in_file -> {{:pending, doc["stands_in"]}, []}
          _ -> lookup(refs.person_ids, doc["stands_in"], "stands-in")
        end

      attrs =
        fields
        |> Map.put(:name, doc["name"])
        |> Map.merge(picture_attrs)
        |> stated(doc, stands_in: {:stands_in_id, stands_in})
        |> then(&if(parts, do: Map.put(&1, :parts, parts), else: &1))

      {:ok, attrs, warnings}
    end
  end

  # A stated picture is written whole (a key it leaves out is unset); left
  # out, the record keeps its picture. An image travels as a data URI and
  # is checked here as an upload is (`Landscape.PictureFile`).
  defp picture_attrs(%{"picture" => picture}, owner) when is_map(picture) do
    kinds = if owner == :system, do: Avatar.system_kinds(), else: Avatar.person_kinds()

    with {:ok, kind} <- picture_atom(picture, "kind", kinds),
         {:ok, colour} <- picture_atom(picture, "colour", Avatar.colours()),
         {:ok, icon} <- picture_atom(picture, "icon", Avatar.icons()),
         {:ok, image} <- picture_image(picture["image"]) do
      attrs = %{picture_kind: kind || :initials, picture_colour: colour}

      attrs =
        if owner == :system,
          do:
            Map.merge(attrs, %{
              picture_icon: icon,
              picture_letters: Pictures.letters(picture["letters"])
            }),
          else: attrs

      {:ok, if(image, do: Map.put(attrs, :picture_image, %{"data" => image}), else: attrs)}
    end
  end

  defp picture_attrs(%{"picture" => nil}, owner),
    do:
      {:ok,
       Map.merge(
         %{picture_kind: :initials, picture_colour: nil},
         if(owner == :system, do: %{picture_icon: nil, picture_letters: nil}, else: %{})
       )}

  defp picture_attrs(%{"picture" => other}, _owner),
    do: {:error, "picture #{inspect(other)} is not a map"}

  defp picture_attrs(_doc, _owner), do: {:ok, %{}}

  defp picture_atom(picture, field, allowed) do
    case picture[field] do
      nil ->
        {:ok, nil}

      value ->
        case Enum.find(allowed, &(to_string(&1) == to_string(value))) do
          nil ->
            {:error,
             "picture #{field} #{inspect(value)} is not one of #{Enum.join(allowed, ", ")}"}

          atom ->
            {:ok, atom}
        end
    end
  end

  defp picture_image(nil), do: {:ok, nil}

  defp picture_image(uri) do
    case Pictures.from_data_uri(uri) do
      {:ok, data} -> {:ok, data}
      :error -> {:error, "picture image is not a base64 data URI"}
    end
  end

  # Left out, a person's parts stay as they are.
  defp part_attrs(%{"parts" => parts}, refs) when is_list(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn
      %{"system" => key, "part" => part}, {:ok, acc} when is_binary(key) ->
        with {:ok, system_id} <- part_system(key, refs),
             part when not is_nil(part) <- Enum.find(SystemRole.parts(), &(to_string(&1) == part)) do
          {:cont, {:ok, [{system_id, part} | acc]}}
        else
          {:error, reason} ->
            {:halt, {:error, reason}}

          nil ->
            {:halt,
             {:error,
              "part #{inspect(part)} is not one of decides, looks_after, is_told, outside_contact"}}
        end

      other, _acc ->
        {:halt, {:error, "part #{inspect(other)} names no system"}}
    end)
    |> case do
      {:ok, parts} -> {:ok, Enum.reverse(parts)}
      error -> error
    end
  end

  defp part_attrs(%{"parts" => other}, _refs),
    do: {:error, "parts is #{inspect(other)}, not a list"}

  defp part_attrs(_doc, _refs), do: {:ok, nil}

  defp part_system(key, refs) do
    case Map.get(refs.system_ids, key) do
      nil ->
        {:error,
         "its part names the system #{inspect(key)}, which is neither here nor in the file"}

      # Only the preview gets here: the systems are written before the people.
      :in_file ->
        {:ok, key}

      id ->
        {:ok, id}
    end
  end

  # Left out, a system's endpoints stay as they are.
  # A system's clients and sites by name. Left out, they stay as they are;
  # a name not here is left out with a warning. One the file writes itself
  # is found when the import writes the systems, after the clients and
  # sites (the preview has no id for it yet and leaves it out).
  defp caller_attrs(%{"callers" => callers}, refs) when is_list(callers) do
    Enum.reduce_while(callers, {:ok, [], []}, fn caller, {:ok, acc, warnings} ->
      case caller_ref(caller, refs) do
        {:ok, nil, warning} -> {:cont, {:ok, acc, warnings ++ List.wrap(warning)}}
        {:ok, ref, _} -> {:cont, {:ok, acc ++ [ref], warnings}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp caller_attrs(%{"callers" => other}, _refs),
    do: {:error, "callers is #{inspect(other)}, not a list"}

  defp caller_attrs(_doc, _refs), do: {:ok, nil, []}

  defp caller_ref(%{"client" => name}, refs) when is_binary(name),
    do: caller_id(refs.client_ids, name, "client", "client:")

  defp caller_ref(%{"site" => name}, refs) when is_binary(name),
    do: caller_id(refs.site_ids, name, "site", "site:")

  defp caller_ref(other, _refs),
    do: {:error, "caller #{inspect(other)} is not a client or a site by name"}

  defp caller_id(ids, name, what, prefix) do
    case Map.get(ids, name) do
      nil -> {:ok, nil, "its #{what} #{inspect(name)} is not here: left out"}
      :in_file -> {:ok, nil, nil}
      id -> {:ok, prefix <> to_string(id), nil}
    end
  end

  defp endpoint_attrs(%{"endpoints" => endpoints}, refs) when is_list(endpoints) do
    Enum.reduce_while(endpoints, {:ok, []}, fn
      %{"host_pattern" => pattern} = endpoint, {:ok, acc} when is_binary(pattern) ->
        case endpoint_environment(endpoint["environment"], refs) do
          {:ok, env_id} ->
            {:cont, {:ok, [%{host_pattern: pattern, environment_id: env_id} | acc]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end

      other, _acc ->
        {:halt, {:error, "endpoint #{inspect(other)} has no host_pattern"}}
    end)
    |> case do
      {:ok, attrs} -> {:ok, Enum.reverse(attrs)}
      error -> error
    end
  end

  defp endpoint_attrs(%{"endpoints" => other}, _refs),
    do: {:error, "endpoints is #{inspect(other)}, not a list"}

  defp endpoint_attrs(_doc, _refs), do: {:ok, nil}

  defp endpoint_environment(nil, _refs), do: {:ok, nil}

  defp endpoint_environment(name, refs) do
    case Map.get(refs.env_ids, name) do
      nil ->
        {:error, "its endpoint's environment #{inspect(name)} is neither here nor in the file"}

      # Only the preview gets here: an environment the file creates is
      # written before the systems, and `apply_group/7` reads `references/1`
      # again for each group, so at apply time it is a real id. A nil here
      # at apply time would widen the endpoint to every environment.
      :in_file ->
        {:ok, nil}

      id ->
        {:ok, id}
    end
  end

  # Puts each attribute whose field the document states, a null included:
  # a field it leaves out keeps the record's value, as `typed_fields/3`
  # does for the plain ones. `field: value` writes the attribute of the
  # field's own name; `field: {attribute, value}` another.
  defp stated(attrs, doc, fields) do
    Enum.reduce(fields, attrs, fn {field, value}, acc ->
      if Map.has_key?(doc, to_string(field)) do
        case value do
          {attribute, value} -> Map.put(acc, attribute, value)
          value -> Map.put(acc, field, value)
        end
      else
        acc
      end
    end)
  end

  defp environment_id(_name, true, _refs), do: {:ok, nil}

  defp environment_id(name, false, refs) do
    case Map.get(refs.env_ids, name) do
      nil -> {:error, "its environment #{inspect(name)} is neither here nor in the file"}
      :in_file -> {:ok, nil}
      id -> {:ok, id}
    end
  end

  # A plain variable carries its value. A secret takes the one supplied,
  # keeps the stored one, or is refused when it has neither.
  defp variable_value(%{"value" => value}, false, _existing, _supplied), do: {:ok, value || ""}
  defp variable_value(_doc, false, nil, _supplied), do: {:ok, ""}
  # A secret made plain needs the plain value: its secret one is never
  # shown, so keeping it would leave the variable without one.
  defp variable_value(_doc, false, %{record: %{is_secret: true}}, _supplied),
    do: {:error, "it is a secret here; give a value to make it a plain variable"}

  defp variable_value(_doc, false, _existing, _supplied), do: {:ok, :keep}

  defp variable_value(_doc, true, _existing, supplied)
       when is_binary(supplied) and supplied != "",
       do: {:ok, supplied}

  defp variable_value(_doc, true, %{record: %{is_secret: true}}, _supplied), do: {:ok, :keep}

  defp variable_value(_doc, true, _existing, _supplied),
    do: {:error, @no_secret}

  defp typed_fields(doc, fields, atom_fields) do
    Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case Map.fetch(doc, to_string(field)) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, value} ->
          if field in atom_fields and is_binary(value) do
            case safe_atom(value) do
              {:ok, atom} -> {:cont, {:ok, Map.put(acc, field, atom)}}
              :error -> {:halt, {:error, "#{field} #{inspect(value)} is not a known value"}}
            end
          else
            {:cont, {:ok, Map.put(acc, field, value)}}
          end
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Map.update(acc, :sign_in_methods, nil, &atoms/1) |> drop_nil()}
      error -> error
    end
  end

  defp drop_nil(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) end)

  # A site that follows the tenant's key exchange setting is written as
  # `tenant`, not left out: a field left out keeps the target's value, so
  # an import could not set a site back to the tenant's setting.
  defp follow_tenant(%{key_exchange_client: :tenant} = attrs),
    do: Map.put(attrs, :key_exchange_client, nil)

  defp follow_tenant(attrs), do: attrs

  defp atoms(nil), do: nil

  defp atoms(values) when is_list(values) do
    Enum.flat_map(values, fn value ->
      case safe_atom(to_string(value)) do
        {:ok, atom} -> [atom]
        :error -> []
      end
    end)
  end

  defp safe_atom(value) do
    {:ok, String.to_existing_atom(value)}
  rescue
    ArgumentError -> :error
  end

  defp lookup(_ids, nil, _what), do: {nil, []}

  defp lookup(ids, name, what) do
    case Map.get(ids, name) do
      nil -> {nil, ["its #{what} #{inspect(name)} is not here: left unset"]}
      id -> {id, []}
    end
  end

  defp lookup_all(ids, names, what) do
    names
    |> List.wrap()
    |> Enum.reduce({[], []}, fn name, {found, warnings} ->
      case lookup(ids, name, what) do
        {nil, w} -> {found, warnings ++ w}
        {id, []} -> {found ++ [id], warnings}
      end
    end)
  end

  # ---- Stored records ----------------------------------------------------------

  # `%{group => %{key => %{record:, doc:} | :ambiguous}}`.
  defp stored(tenant_id) do
    with {:ok, refs} <- references(tenant_id),
         {:ok, envs} <- read(Environment, tenant_id),
         {:ok, vars} <- read(Variable, tenant_id),
         {:ok, sites} <- read(ReverseSite, tenant_id, load: [:hostnames]),
         {:ok, users} <- read(Client, tenant_id),
         {:ok, systems} <- read(ExternalSystem, tenant_id, load: [:endpoints]),
         {:ok, dismissed} <- read(DismissedHost, tenant_id),
         {:ok, people} <- read(Person, tenant_id, load: [roles: [:external_system]]) do
      env_names = Map.new(envs, &{&1.id, &1.name})
      site_names = Map.new(sites, &{&1.id, &1.name})
      person_names = Map.new(people, &{&1.id, &1.name})

      {:ok,
       %{
         environments: :environments |> by_key(envs, &environment_doc/1) |> put_builtin(envs),
         tenant_variables: by_key(:tenant_variables, vars, &variable_doc(&1, env_names)),
         reverse_sites: by_key(:reverse_sites, sites, &site_doc(&1, refs)),
         clients: by_key(:clients, users, &user_doc(&1, site_names, refs)),
         systems: by_key(:systems, systems, &system_doc(&1, env_names, refs)),
         dismissed_hosts: by_key(:dismissed_hosts, dismissed, &dismissed_doc/1),
         people: by_key(:people, people, &person_doc(&1, person_names, refs))
       }}
    end
  end

  # The built-in Saved environment under `:builtin` too, which the file's
  # built-in one matches (`stored_for/4`).
  defp put_builtin(by_key, envs) do
    case Enum.find(envs, & &1.builtin) do
      nil -> by_key
      env -> Map.put(by_key, :builtin, %{record: env, doc: environment_doc(env)})
    end
  end

  defp by_key(group, records, to_doc) do
    records
    |> Enum.map(fn record ->
      doc = to_doc.(record)
      {key(group, doc), %{record: record, doc: doc}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn
      {key, [one]} -> {key, one}
      {key, _many} -> {key, :ambiguous}
    end)
  end

  # Names to ids and back for what records refer to.
  defp references(tenant_id) do
    with {:ok, envs} <- read(Environment, tenant_id),
         {:ok, sites} <- read(ReverseSite, tenant_id),
         {:ok, plans} <- read(UsagePlan, tenant_id),
         {:ok, issuers} <- read(TrustedIssuer, tenant_id),
         {:ok, certs} <- read(ServerCertificate, tenant_id),
         {:ok, systems} <- read(ExternalSystem, tenant_id),
         {:ok, clients} <- read(Client, tenant_id),
         {:ok, people} <- read(Person, tenant_id),
         {:ok, pictures} <- Pictures.tenant_data_uris(tenant_id) do
      {:ok,
       %{
         tenant_id: tenant_id,
         pictures: pictures,
         client_ids: unique_ids(clients, :display_name),
         client_names: Map.new(clients, &{to_string(&1.id), &1.display_name}),
         site_names: Map.new(sites, &{to_string(&1.id), &1.name}),
         env_ids: unique_ids(envs, :name),
         env_names: Map.new(envs, &{&1.id, &1.name}),
         site_ids: unique_ids(sites, :name),
         plan_ids: unique_ids(plans, :name),
         plan_names: Map.new(plans, &{&1.id, &1.name}),
         issuer_ids: unique_ids(issuers, :name),
         issuer_names: Map.new(issuers, &{&1.id, &1.name}),
         certificate_ids: unique_ids(certs, :name),
         certificate_names: Map.new(certs, &{&1.id, &1.name}),
         system_ids: unique_ids(systems, :key),
         person_ids: unique_ids(people, :name)
       }}
    end
  end

  # A name two records share finds neither.
  defp unique_ids(records, field) do
    records
    |> Enum.group_by(&Map.get(&1, field), & &1.id)
    |> Enum.flat_map(fn
      {name, [id]} when is_binary(name) -> [{name, id}]
      _ -> []
    end)
    |> Map.new()
  end

  defp read(resource, tenant_id, opts \\ []) do
    resource
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.read(Keyword.merge([tenant: tenant_id, authorize?: false], opts))
    |> case do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Export/import: could not read #{inspect(resource)} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, "could not read this tenant's #{resource_label(resource)}"}
    end
  end

  defp resource_label(Environment), do: "environments"
  defp resource_label(Variable), do: "variables"
  defp resource_label(ReverseSite), do: "reverse sites"
  defp resource_label(Client), do: "clients"
  defp resource_label(UsagePlan), do: "usage plans"
  defp resource_label(TrustedIssuer), do: "trusted issuers"
  defp resource_label(ServerCertificate), do: "server certificates"
  defp resource_label(ExternalSystem), do: "systems"
  defp resource_label(DismissedHost), do: "dismissed hosts"
  defp resource_label(Person), do: "people"
end
