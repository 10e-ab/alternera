defmodule AlterneraProxy.Pipelines.Releases do
  @moduledoc """
  Which saved state of a tenant's pipelines a request gets, and the releases
  that decide it: made ready (`create/3`), then activated (`activate/3`) or
  exported.

  With the tenant's `release_control` off a save goes live at once, as it
  always did. With it on, the stored row is the *candidate* and everyone
  gets the revision `released_revision` names, read back from its version
  (`Revisions`). A pipeline never released is out of the live list; a
  disabled row is out of it whatever was released, so the off switch does
  not wait for a release. `live_pipelines/1` is what the engine's list and a
  compile are built from.

  Preview traffic gets the candidate: a request with the tenant's preview
  token (`ALTERNERA-RELEASE-PREVIEW`, or the query parameter
  `alternera_release_preview` where a browser cannot set a header), or from a
  proxy user in `release_preview_proxy_user_ids`, or a replay with a
  single-use pass (`replay_pass/1`). `preview/2` answers per request. A
  preview can be aimed at a ready release instead, so what is tested is what
  its activation serves (`preview_pipelines/1`). With release control on the
  token never goes upstream, valid or not, and `DataRedactor.Scope` redacts
  it from what is recorded. With it off `preview/2` reads nothing of the
  request, so a tenant that does not use releases pays nothing for them: the
  name is then ordinary traffic. `turn_off/2` revokes the token, so what a
  client still sends by then is no credential.

  A candidate request runs interpreted from a list read for it alone: it
  bypasses the tenant's caches rather than keep a second set, and its Call
  steps find the candidates through `:pipeline_call_targets`, as a pipeline
  test's do. So one preview request costs a database read, which is why the
  token has to pass before anything is read.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.DataRedactor.Scope
  alias AlterneraProxy.Pipelines.CallTargets
  alias AlterneraProxy.Pipelines.ChangeRevert
  alias AlterneraProxy.Pipelines.Changes.ClearCacheAfterChange
  alias AlterneraProxy.Pipelines.CompilationSupervisor
  alias AlterneraProxy.Pipelines.CompiledModule
  alias AlterneraProxy.Pipelines.OverLimitNotices
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Pipelines.Storage
  alias AlterneraProxy.Pipelines.Triggers.Transfer
  alias AlterneraProxy.Pipelines.VariableManifest
  alias AlterneraProxy.Proxy.InternalAuth
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.SystemActor

  @header Scope.release_token_header()
  @replay_pass_prefix "replay."
  @query_param Scope.release_token_query_param()
  @token_bytes 32
  @default_token_hours 30 * 24

  @doc "The request header that carries the preview token."
  def header, do: @header

  @doc "The query parameter that carries the preview token."
  def query_param, do: @query_param

  # ── What a request gets ────────────────────────────────────────────────

  @doc """
  What `request` gets: `{:live, request}` or `{:candidate, request}`, the
  request without its token. A request that was already told so (the
  decision pass after the body was read) keeps its answer.
  """
  @spec preview(map(), String.t() | nil) :: {:live | :candidate, map()}
  def preview(%{release_candidate: true} = request, _tenant_id), do: {:candidate, request}

  def preview(request, tenant_id) when is_binary(tenant_id) do
    settings = SettingsCache.get_settings(tenant_id)

    if Map.get(settings, :release_control) == true do
      {token, stripped} = take_token(request)

      if candidate?(settings, token, request, tenant_id),
        do: {:candidate, Map.put(stripped, :release_candidate, true)},
        else: {:live, stripped}
    else
      {:live, request}
    end
  end

  def preview(request, _tenant_id), do: {:live, request}

  @doc """
  A value for the token header that lets one replay of `tenant_id` through,
  whether or not the tenant has a token. The token is stored only as a hash,
  so Replay cannot send it; this is spent by the request it was made for and
  dies in `InternalAuth`'s TTL otherwise.
  """
  @spec replay_pass(String.t()) :: String.t()
  def replay_pass(tenant_id) when is_binary(tenant_id) do
    @replay_pass_prefix <> InternalAuth.issue(tenant_id, release_preview: true)
  end

  @doc "A release as a person reads it."
  @spec label(PipelineRelease.t()) :: String.t()
  def label(%{version: version, name: name}) when is_binary(version),
    do: if(name, do: "Release #{version}: #{name}", else: "Release #{version}")

  def label(%{number: number, name: nil}), do: "Release #{number}"
  def label(%{number: number, name: name}), do: "Release #{number}: #{name}"

  @doc "What preview traffic of `tenant_id` gets, as a sentence's end."
  @spec preview_target(String.t()) :: String.t()
  def preview_target(tenant_id) do
    case Map.get(SettingsCache.get_settings(tenant_id), :release_preview_release_id) do
      nil -> "the saved pipelines"
      id -> preview_target(tenant_id, id)
    end
  end

  defp preview_target(tenant_id, release_id) do
    case get(tenant_id, release_id, SystemActor.new()) do
      {:ok, release} -> label(release)
      {:error, _logged} -> "the release preview"
    end
  end

  @doc "Whether saves in `tenant_id` wait for a release."
  @spec control?(String.t() | nil) :: boolean()
  def control?(tenant_id) do
    is_binary(tenant_id) and
      SettingsCache.get_setting(tenant_id, :release_control, false) == true
  end

  @access_fields [:access_groups, :access_proxy_users, :access_scopes]

  @doc """
  What callers of `pipeline` meet now when its saved access block
  (`Pipelines.Access`) is not yet live: `:saved` when the saved block is in
  force (release control off, or the live revision has the same block),
  `:not_released` when no active release holds the pipeline, so nothing of
  it runs, or `{:revision, number, block}` with the live revision's block
  (`access_groups`, `access_proxy_users`, `access_scopes`). `:error` when
  the live revision cannot be read (logged).
  """
  @spec live_access(map()) ::
          :saved | :not_released | {:revision, pos_integer(), map()} | :error
  def live_access(%{tenant_id: tenant_id, id: id} = pipeline) do
    released = Map.get(pipeline, :released_revision)

    cond do
      not control?(tenant_id) -> :saved
      is_nil(released) -> :not_released
      released == Map.get(pipeline, :revision) -> :saved
      true -> live_block(tenant_id, id, released, access_block(pipeline))
    end
  end

  def live_access(_pipeline), do: :saved

  defp live_block(tenant_id, id, released, saved) do
    case Revisions.fetch_whole(tenant_id, id, released) do
      {:ok, live, _saved_at} ->
        case access_block(live) do
          ^saved -> :saved
          block -> {:revision, released, block}
        end

      {:error, error} ->
        Logger.error(
          "Failed to read released revision #{released} of pipeline #{id} for its access block: " <>
            inspect(error)
        )

        :error
    end
  end

  defp access_block(pipeline),
    do:
      Map.new(
        @access_fields,
        &{&1, Enum.map(Map.get(pipeline, &1) || [], fn v -> to_string(v) end)}
      )

  defp candidate?(settings, token, request, tenant_id) do
    replay_pass_valid?(token, tenant_id) or token_valid?(settings, token) or
      request_proxy_user(request) in (Map.get(settings, :release_preview_proxy_user_ids) || [])
  end

  defp request_proxy_user(request) do
    case request[:auth_info] do
      %{proxy_user_id: id} when is_binary(id) -> id
      _none -> :no_proxy_user
    end
  end

  # Only what carries the prefix reaches `InternalAuth`, whose refusals are
  # logged as attacks: a wrong token here is an ordinary typing mistake.
  defp replay_pass_valid?(@replay_pass_prefix <> pass, tenant_id) do
    match?({:ok, %{tenant_id: ^tenant_id, release_preview: true}}, InternalAuth.consume(pass))
  end

  defp replay_pass_valid?(_token, _tenant_id), do: false

  defp token_valid?(_settings, nil), do: false

  defp token_valid?(settings, token) do
    with hash when is_binary(hash) <- Map.get(settings, :release_preview_token_hash),
         %DateTime{} = expires_at <- Map.get(settings, :release_preview_expires_at) do
      DateTime.compare(expires_at, DateTime.utc_now()) == :gt and
        Plug.Crypto.secure_compare(hash, hash_token(token))
    else
      _none -> false
    end
  end

  # The token out of the headers and the query, and the request without it.
  # Only a request that carries one is rewritten: `release_token_stripped`
  # tells the engine this request cannot go out as the bytes received.
  #
  # A `Referer` on the request's own host also carries it: a page previewed
  # with the query parameter loads its own scripts and styles with a URL
  # the page wrote, without the token, and the browser names the page in
  # `Referer`. The parameter leaves every `Referer`, whichever host, so it
  # never goes on.
  defp take_token(request) do
    {from_header, headers} = take_header(request[:headers])
    {from_referer, headers, referer?} = take_referer(headers, request[:host])
    {from_query, query} = take_query(request[:query_string])

    case {from_header || from_query || from_referer, referer?} do
      {nil, false} ->
        {nil, request}

      {token, _referer?} ->
        {token,
         request
         |> Map.put(:release_token_stripped, true)
         |> put_headers(headers)
         |> put_query(query, from_query)}
    end
  end

  defp take_header(headers) when is_map(headers) do
    # Names keep the client's case, so one request can hold several of these.
    case Enum.filter(Map.keys(headers), &(String.downcase(to_string(&1)) == @header)) do
      [] -> {nil, headers}
      [key | _more] = keys -> {to_string(Map.get(headers, key)), Map.drop(headers, keys)}
    end
  end

  defp take_header(headers), do: {nil, headers}

  # `{token, headers, rewritten?}`: the token from a `Referer` on `host`
  # (nil from another host), and the headers with the parameter out of
  # every `Referer`.
  defp take_referer(headers, host) when is_map(headers) do
    Enum.reduce(headers, {nil, headers, false}, fn {key, value}, {token, acc, rewritten?} ->
      with "referer" <- String.downcase(to_string(key)),
           true <- is_binary(value),
           [base, query] <- String.split(value, "?", parts: 2),
           {found, rest} when is_binary(found) <- take_query(query) do
        referer = if rest == "", do: base, else: base <> "?" <> rest
        token = token || if(same_host?(base, host), do: found)
        {token, Map.put(acc, key, referer), true}
      else
        _not_ours -> {token, acc, rewritten?}
      end
    end)
  end

  defp take_referer(headers, _host), do: {nil, headers, false}

  defp same_host?(url, host) when is_binary(host) do
    case URI.parse(url) do
      %URI{host: referer_host} when is_binary(referer_host) ->
        String.downcase(referer_host) == host |> String.downcase() |> bare_host()

      _no_host ->
        false
    end
  end

  defp same_host?(_url, _host), do: false

  # `Host` may carry a port; an IPv6 literal keeps its brackets in `Host`
  # and loses them in a parsed URI.
  defp bare_host("[" <> rest), do: rest |> String.split("]") |> hd()

  defp bare_host(host) do
    case String.split(host, ":") do
      [name, _port] -> name
      _bare_or_ipv6 -> host
    end
  end

  defp take_query(query) when is_binary(query) and query != "" do
    {ours, others} =
      query
      |> String.split("&")
      |> Enum.split_with(&(&1 == @query_param or String.starts_with?(&1, @query_param <> "=")))

    case ours do
      [] -> {nil, query}
      [pair | _more] -> {decoded_value(pair), Enum.join(others, "&")}
    end
  end

  defp take_query(query), do: {nil, query}

  # A value that does not decode is a wrong token: it still has to come off.
  defp decoded_value(pair) do
    pair |> String.split("=", parts: 2) |> List.last() |> URI.decode_www_form()
  rescue
    ArgumentError -> ""
  end

  defp put_headers(request, headers),
    do: if(is_map(headers), do: Map.put(request, :headers, headers), else: request)

  defp put_query(request, _query, nil), do: request

  defp put_query(request, query, _token) do
    empty? = query == ""

    request
    |> Map.put(:query_string, if(empty?, do: nil, else: query))
    |> Map.update(:query_params, %{}, &Map.delete(&1 || %{}, @query_param))
    |> Map.update(:url, nil, &strip_url_token(&1, empty?, query))
  end

  defp strip_url_token(nil, _empty?, _query), do: nil

  defp strip_url_token(url, empty?, query) do
    case String.split(to_string(url), "?", parts: 2) do
      [base, _query] -> if empty?, do: base, else: base <> "?" <> query
      [_no_query] -> url
    end
  end

  @doc """
  The pipelines everyone gets, in evaluation order: `{:ok, pipelines}` or
  `:error` (logged). A released revision that cannot be read fails the
  whole list: a list without it could skip an auth pipeline, and serving the
  candidate in its place would be a release nobody made. The engine then
  keeps the list it last served (`Engine`).
  """
  @spec live_pipelines(String.t()) :: {:ok, [Pipeline.t()]} | :error
  def live_pipelines(tenant_id) do
    case release_control(tenant_id) do
      {:ok, true} -> released_pipelines(tenant_id)
      {:ok, false} -> candidate_pipelines(tenant_id)
      :error -> :error
    end
  end

  @doc "What a save adds to its message: that it is not live yet, or nothing."
  @spec save_note(String.t() | nil) :: String.t()
  def save_note(tenant_id) do
    if control?(tenant_id),
      do: " It is not live until it is released.",
      else: ""
  end

  @doc "The stored pipelines preview traffic gets: `{:ok, pipelines}` or `:error` (logged)."
  @spec candidate_pipelines(String.t()) :: {:ok, [Pipeline.t()]} | :error
  def candidate_pipelines(tenant_id) do
    case Pipeline.list_enabled_pipelines_by_tenant(tenant_id,
           actor: SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        if refused_query?(error) do
          # The query was refused, not unanswered (an id that is no
          # tenant's): such a tenant has no pipelines, which is not a
          # failed read.
          Logger.warning("No pipelines for tenant #{tenant_id}: #{Exception.message(error)}")
          {:ok, []}
        else
          Logger.error("Failed to fetch pipelines for tenant #{tenant_id}: #{inspect(error)}")
          :error
        end
    end
  end

  # A read the database refused rather than failed to answer: every error
  # is the query's own (`Ash.Error.Query.*`, an id the filter cannot take),
  # none the data layer's (`Ash.Error.Invalid.Unavailable` is a lock that
  # could not be had, and shares the class). Such a read is "no rows";
  # anything else is a read that may succeed next time, and the engine
  # refuses the request meanwhile (`Engine.refuse_unread/3`).
  defp refused_query?(%Ash.Error.Invalid{errors: [_ | _] = errors}) do
    Enum.all?(errors, fn
      %module{} -> module |> Module.split() |> Enum.take(3) == ["Ash", "Error", "Query"]
      _other -> false
    end)
  end

  defp refused_query?(_error), do: false

  @doc """
  What preview traffic gets: the release it is aimed at
  (`release_preview_release_id`), which is what is live with that release's
  pinned revisions over it, so what is tested is what Activate serves; or
  what is stored. `{:ok, pipelines}` or `:error` (logged).
  """
  @spec preview_pipelines(String.t()) :: {:ok, [Pipeline.t()]} | :error
  def preview_pipelines(tenant_id) do
    with {:ok, pipelines, _api_versions} <- preview_set(tenant_id), do: {:ok, pipelines}
  end

  @doc """
  `preview_pipelines/1` with the API versions that preview traffic reads
  for a step with no version of its own (`ApiDefinitions.ApiVersions`):
  those the aimed-at release recorded, from the same read of it, or nil
  for the Draft of every definition (no release aimed at, or one that
  recorded none). `{:ok, pipelines, api_versions}` or `:error` (logged).
  """
  @spec preview_set(String.t()) :: {:ok, [Pipeline.t()], map() | nil} | :error
  def preview_set(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :release_preview_release_id, nil) do
      nil ->
        with {:ok, pipelines} <- candidate_pipelines(tenant_id), do: {:ok, pipelines, nil}

      release_id ->
        release_pipelines(tenant_id, release_id)
    end
  end

  defp release_pipelines(tenant_id, release_id) do
    case get(tenant_id, release_id, SystemActor.new()) do
      {:ok, release} ->
        with {:ok, pipelines} <- released_pipelines(tenant_id, release.selection),
             do: {:ok, pipelines, release.api_versions}

      {:error, _logged} ->
        :error
    end
  end

  @doc """
  What one side of a comparison serves, for `ReleaseCompare`: `:live`,
  what everyone gets now (`live_pipelines/1`); `:saved`, what is stored
  (`candidate_pipelines/1`); `{:selected, ids}`, what a release of just
  those pipelines at their saved revisions would serve once activated
  (what is live with them over it, the set the Releases tab's Create
  release pins); or a release: a ready one as its activation
  would serve it now (what is live with its selection over it, as a
  preview aimed at it gets), an activated one as it served when it went
  live (its `items`, each read back at its revision, a pipeline deleted
  since included; disabled at that revision left out).

  `{:ok, pipelines, unreadable}`, in evaluation order, `unreadable` the ids
  of an activated release's pipelines no whole version holds (logged); or
  `:error` (logged).
  """
  @spec served(String.t(), :live | :saved | {:selected, [String.t()]} | PipelineRelease.t()) ::
          {:ok, [Pipeline.t()], [String.t()]} | :error
  def served(tenant_id, :live), do: with_none_unreadable(live_pipelines(tenant_id))
  def served(tenant_id, :saved), do: with_none_unreadable(candidate_pipelines(tenant_id))

  def served(tenant_id, {:selected, ids}) do
    with {:ok, rows} <- candidate_pipelines(tenant_id) do
      over =
        for row <- rows,
            to_string(row.id) in ids,
            into: %{},
            do: {to_string(row.id), row.revision}

      with_none_unreadable(released_pipelines(tenant_id, over))
    end
  end

  def served(tenant_id, %PipelineRelease{activated_at: nil, selection: selection}),
    do: with_none_unreadable(released_pipelines(tenant_id, selection || %{}))

  def served(tenant_id, %PipelineRelease{items: items, number: number}) do
    {pipelines, unreadable} =
      (items || %{})
      |> Enum.sort()
      |> Enum.reduce({[], []}, fn {id, revision}, {acc, unreadable} ->
        case Revisions.fetch_whole(tenant_id, id, revision) do
          {:ok, %{enabled: true} = pipeline, _saved_at} ->
            {[pipeline | acc], unreadable}

          {:ok, _disabled, _saved_at} ->
            {acc, unreadable}

          {:error, error} ->
            Logger.warning(
              "Release #{number} of tenant #{tenant_id}: revision #{revision} of pipeline " <>
                "#{id} cannot be read (#{inspect(error)}), left out of the comparison"
            )

            {acc, [id | unreadable]}
        end
      end)

    {:ok, Enum.sort_by(pipelines, &{&1.priority, &1.name}), Enum.reverse(unreadable)}
  end

  defp with_none_unreadable({:ok, pipelines}), do: {:ok, pipelines, []}
  defp with_none_unreadable(:error), do: :error

  @doc "The candidates as a preview request's Call steps find them."
  @spec call_targets([map()], String.t()) :: map()
  def call_targets(pipelines, tenant_id), do: CallTargets.by_id_and_name(pipelines, tenant_id)

  defp release_control(tenant_id) do
    query = Tenant |> Ash.Query.filter(id == ^tenant_id) |> Ash.Query.select([:release_control])

    case Ash.read_one(query, authorize?: false) do
      {:ok, %{release_control: control}} ->
        {:ok, control == true}

      {:ok, nil} ->
        {:ok, false}

      {:error, error} ->
        # A refused query (an id that is no tenant's) reads as `{:ok, nil}`
        # does: no such tenant, not a failed read.
        if refused_query?(error) do
          {:ok, false}
        else
          Logger.error("Failed to read release control of tenant #{tenant_id}: #{inspect(error)}")

          :error
        end
    end
  end

  defp released_pipelines(tenant_id, over \\ %{}) do
    with {:ok, rows} <- candidate_pipelines(tenant_id) do
      rows
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case released_state(%{row | released_revision: revision(row, over)}, tenant_id) do
          {:ok, %{enabled: true} = pipeline} -> {:cont, {:ok, [pipeline | acc]}}
          {:ok, _disabled_or_never_released} -> {:cont, {:ok, acc}}
          :error -> {:halt, :error}
        end
      end)
      |> case do
        {:ok, pipelines} -> {:ok, Enum.sort_by(pipelines, &{&1.priority, &1.name})}
        :error -> :error
      end
    end
  end

  defp revision(row, over), do: Map.get(over, to_string(row.id), row.released_revision)

  defp released_state(%{released_revision: nil} = row, _tenant_id),
    do: {:ok, %{row | enabled: false}}

  defp released_state(%{revision: same, released_revision: same} = row, _tenant_id),
    do: {:ok, row}

  defp released_state(row, tenant_id) do
    case Revisions.fetch_whole(tenant_id, row.id, row.released_revision) do
      {:ok, pipeline, _saved_at} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.error(
          "Failed to read released revision #{row.released_revision} of pipeline #{row.id}: " <>
            inspect(error)
        )

        :error
    end
  end

  # ── Releasing ──────────────────────────────────────────────────────────

  @doc """
  A ready release: nothing live changes until `activate/3`. `opts`:
  `:pipeline_ids` (pinned at their current revision), or `:revisions`
  (pipeline id => revision), and `:name`, `:note`, `:imported_from`, and
  `:triggers` (pipeline id => trigger documents) in place of the saved
  ones, and `:api_versions` (API definition id => version) in place of
  the Active ones.
  """
  @spec create(String.t(), term(), keyword()) :: {:ok, PipelineRelease.t()} | {:error, term()}
  def create(tenant_id, actor, opts \\ []) do
    write_row(:prepare, tenant_id, actor, %{
      version: opts[:version],
      name: opts[:name],
      note: opts[:note],
      imported_from: opts[:imported_from],
      pipeline_ids: opts[:pipeline_ids],
      revisions: opts[:revisions],
      triggers: opts[:triggers],
      api_versions: opts[:api_versions]
    })
  end

  @doc """
  Makes a ready release live, over what is live now. Refused with
  `{:error, {:missing_variables, items}}` while a tenant variable its
  pipelines reference is missing here or of the other kind
  (`variable_check/1`): the steps would fail `unresolved_variable` on
  live traffic. It checks the tenant as it is now, so a variable deleted
  or renamed since the import counts too. Refused with `{:error,
  {:trigger_kinds, clashes}}` while a trigger it froze has the name of one
  here of the other kind (`Triggers.Transfer.kind_clashes/3`): a trigger
  keeps its kind, so writing it would fail after the pipelines went live.
  """
  @spec activate(Tenant.t(), String.t(), term()) :: {:ok, PipelineRelease.t()} | {:error, term()}
  def activate(%Tenant{} = tenant, release_id, actor) do
    with {:ok, release} <- get(tenant.id, release_id, actor),
         :ok <- variables_ready(release),
         :ok <- triggers_ready(release),
         {:ok, activated} <- change_release(release, :activate, actor) do
      follow_compiled(tenant.id)
      OverLimitNotices.release_activated(tenant.id, activated.items)
      clear_preview_target(tenant, release_id, actor)
      {:ok, activated}
    end
  end

  @doc """
  The tenant variables a release's pipelines reference
  (`Pipelines.VariableManifest`), each against the tenant now, with the
  plain values its file suggested when it was imported: `{:ok, items,
  unseen}`, `unseen` the steps that may read variables by a name nothing
  shows, or `{:error, reason}` (logged) when a pinned revision cannot be
  read. A ready release is read at its selection; an activated one at its
  `items`.
  """
  @spec variable_check(PipelineRelease.t()) ::
          {:ok, [VariableManifest.item()], [VariableManifest.place()]} | {:error, term()}
  def variable_check(%PipelineRelease{tenant_id: tenant_id} = release) do
    held = if release.activated_at, do: release.items, else: release.selection

    with {:ok, pipelines} <- held_pipelines(tenant_id, held || %{}) do
      manifest = pipelines |> with_triggers(release.pinned_triggers) |> VariableManifest.of()
      items = VariableManifest.check(manifest, tenant_id, suggestions(release))
      {:ok, items, manifest.unseen}
    end
  end

  # The triggers the release froze, by pipeline, for the manifest to read
  # their variables too.
  defp with_triggers(pipelines, %{} = pinned) do
    Enum.map(pipelines, fn pipeline ->
      Map.put(pipeline, :triggers, Map.get(pinned, to_string(pipeline.id), []))
    end)
  end

  defp with_triggers(pipelines, _none), do: pipelines

  defp suggestions(%{imported_from: %{"variable_suggestions" => %{} = suggestions}}),
    do: for({name, value} <- suggestions, is_binary(value), into: %{}, do: {name, value})

  defp suggestions(_release), do: %{}

  defp held_pipelines(tenant_id, held) do
    Enum.reduce_while(held, {:ok, []}, fn {id, revision}, {:ok, acc} ->
      case Revisions.fetch_whole(tenant_id, id, revision) do
        {:ok, pipeline, _saved_at} ->
          {:cont, {:ok, [pipeline | acc]}}

        {:error, error} ->
          Logger.error(
            "Failed to read pipeline #{id} at revision #{revision} for its variables: " <>
              inspect(error)
          )

          {:halt, {:error, error}}
      end
    end)
  end

  # An activated release is refused by `change_release/3` for that; its
  # variables are not the reason.
  defp variables_ready(%PipelineRelease{activated_at: %DateTime{}}), do: :ok

  defp variables_ready(release) do
    with {:ok, items, _unseen} <- variable_check(release) do
      case VariableManifest.missing(items) do
        [] ->
          :ok

        missing ->
          Logger.warning(
            "Release #{release.number} of tenant #{release.tenant_id} not activated: it " <>
              VariableManifest.missing_text(missing)
          )

          {:error, {:missing_variables, missing}}
      end
    end
  end

  defp triggers_ready(%PipelineRelease{activated_at: %DateTime{}}), do: :ok

  defp triggers_ready(release) do
    pinned = release.pinned_triggers || %{}
    ids = Map.keys(release.selection || %{})

    case Transfer.kind_clashes(pinned, ids, release.tenant_id) do
      [] ->
        :ok

      clashes ->
        Logger.warning(
          "Release #{release.number} of tenant #{release.tenant_id} not activated: " <>
            Transfer.clash_text(clashes)
        )

        {:error, {:trigger_kinds, clashes}}
    end
  end

  @doc """
  Changes what a ready release holds: `:add`, pipeline ids pinned at their
  current revision (one held already moves to it), `:revisions`, pipeline
  id => the exact revision to hold, `:remove`, ids taken out. Refused on an
  activated release or one left empty.
  """
  @spec change_selection(String.t(), String.t(), term(), keyword()) ::
          {:ok, PipelineRelease.t()} | {:error, term()}
  def change_selection(tenant_id, release_id, actor, opts) do
    with {:ok, release} <- get(tenant_id, release_id, actor) do
      release
      |> Ash.Changeset.for_update(
        :change_selection,
        %{add: opts[:add] || [], remove: opts[:remove] || [], revisions: opts[:revisions] || %{}},
        actor: actor,
        tenant: tenant_id
      )
      |> Ash.update()
      |> tap(fn
        {:error, error} ->
          Logger.error("Failed to change what release #{release_id} holds: #{inspect(error)}")

        _changed ->
          :ok
      end)
    end
  end

  @doc """
  Takes some of a pipeline's changes out of a ready release and keeps them
  saved. A release holds whole revisions, so this makes two saves of the
  pipeline, as `actor`, in one transaction: the revision the release holds
  with `picks` (`ChangeRevert`'s names) put back as what is live has them,
  which the release then holds; then the pipeline as it was saved, so what
  is saved is unchanged and differs from the release by just those changes.

  With release control on, so neither save goes live. `{:ok, release}` or
  `{:error, reason}`, logged.
  """
  @spec leave_out(String.t(), String.t(), String.t(), [String.t()], term()) ::
          {:ok, PipelineRelease.t()} | {:error, term()}
  def leave_out(tenant_id, release_id, pipeline_id, picks, actor) do
    Repo.transaction(fn ->
      with {:ok, release} <- get(tenant_id, release_id, actor),
           :ok <- leave_out_allowed(tenant_id, release),
           {:ok, pipeline} <- Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id),
           {:ok, held} <- held_revision(tenant_id, release, pipeline),
           {:ok, live} <- live_revision(tenant_id, pipeline),
           {:ok, attrs} <- ChangeRevert.revert(live, held, picks),
           {:ok, without} <- save(pipeline, attrs, actor, tenant_id),
           {:ok, _as_saved} <-
             save(without, Map.take(pipeline, Map.keys(attrs)), actor, tenant_id),
           {:ok, release} <-
             change_selection(tenant_id, release_id, actor,
               revisions: %{without.id => without.revision}
             ) do
        release
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> tap(fn
      {:error, error} ->
        Logger.error(
          "Failed to take #{inspect(picks)} of pipeline #{pipeline_id} out of release " <>
            "#{release_id}: #{inspect(error)}"
        )

      _ok ->
        :ok
    end)
  end

  defp save(pipeline, attrs, actor, tenant_id) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant_id)
    |> Ash.update()
  end

  defp leave_out_allowed(tenant_id, %PipelineRelease{activated_at: nil}) do
    if control?(tenant_id), do: :ok, else: {:error, :release_control_off}
  end

  defp leave_out_allowed(_tenant_id, _activated), do: {:error, :release_not_ready}

  # The pipeline as the release holds it: the row when that is its latest
  # save, else the revision read back.
  defp held_revision(tenant_id, %{selection: selection}, pipeline) do
    case Map.get(selection || %{}, to_string(pipeline.id)) do
      nil ->
        {:error, :not_held}

      revision when revision == pipeline.revision ->
        {:ok, pipeline}

      revision ->
        case Revisions.fetch_whole(tenant_id, pipeline.id, revision) do
          {:ok, held, _saved_at} -> {:ok, held}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp live_revision(_tenant_id, %{released_revision: nil}), do: {:error, :never_released}

  defp live_revision(tenant_id, pipeline) do
    case Revisions.fetch_whole(tenant_id, pipeline.id, pipeline.released_revision) do
      {:ok, live, _saved_at} -> {:ok, live}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Deletes a ready release."
  @spec discard(Tenant.t(), String.t(), term()) :: :ok | {:error, term()}
  def discard(%Tenant{} = tenant, release_id, actor) do
    with {:ok, release} <- get(tenant.id, release_id, actor),
         :ok <- destroy_release(release, actor) do
      clear_preview_target(tenant, release_id, actor)
      :ok
    end
  end

  @doc "Goes back to an earlier release: a new release with its set."
  @spec roll_back(String.t(), String.t(), term(), keyword()) ::
          {:ok, PipelineRelease.t()} | {:error, term()}
  def roll_back(tenant_id, release_id, actor, opts \\ []) do
    write(tenant_id, actor, %{
      name: opts[:name],
      note: opts[:note],
      from_release_id: release_id
    })
  end

  @doc "One release of the tenant."
  @spec get(String.t(), String.t(), term()) :: {:ok, PipelineRelease.t()} | {:error, term()}
  def get(tenant_id, release_id, actor) do
    case Ash.get(PipelineRelease, release_id, actor: actor, tenant: tenant_id) do
      {:ok, release} ->
        {:ok, release}

      {:error, error} ->
        Logger.error("Failed to read release #{release_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp change_release(release, action, actor) do
    release
    |> Ash.Changeset.for_update(action, %{}, actor: actor, tenant: release.tenant_id)
    |> Ash.update()
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to #{action} release #{release.id}: #{inspect(error)}")

      _changed ->
        :ok
    end)
  end

  defp destroy_release(release, actor) do
    result =
      release
      |> Ash.Changeset.for_destroy(:discard, %{}, actor: actor, tenant: release.tenant_id)
      |> Ash.destroy()

    case result do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to delete release #{release.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # A preview aimed at a release that is live or gone would show nothing
  # new: it goes back to what is saved.
  defp clear_preview_target(tenant, release_id, actor) do
    if SettingsCache.get_setting(tenant.id, :release_preview_release_id, nil) == release_id do
      set_preview_release(tenant, nil, actor)
    end

    :ok
  end

  defp write(tenant_id, actor, input) do
    with {:ok, release} <- create_release(tenant_id, actor, input) do
      follow_compiled(tenant_id)
      {:ok, release}
    end
  end

  # An active compiled version holds the set it was built from, so a
  # release would not reach traffic. The tenant goes interpreted, which
  # serves the release from the next request, and a compile from the
  # released list brings it back (`compile_tenant/2` activates what it
  # builds). Without the compile licence it stays interpreted. A version
  # pinned on a proxy user is that user's own choice and is left alone.
  defp follow_compiled(tenant_id) do
    case active_compiled_version(tenant_id) do
      nil ->
        :ok

      version ->
        case Storage.set_active_version(tenant_id, nil) do
          {:ok, _status} ->
            Phoenix.PubSub.broadcast(
              AlterneraProxy.PubSub,
              "pipelines:releases",
              {:pipelines_released, tenant_id, node()}
            )

            recompile(tenant_id)

          {:error, error} ->
            Logger.error(
              "A release of tenant #{tenant_id} left compiled version #{version} active: " <>
                inspect(error)
            )
        end
    end
  end

  defp recompile(tenant_id) do
    case CompilationSupervisor.compile_tenant(tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning("Tenant #{tenant_id} stays interpreted: #{inspect(error)}")
    end
  end

  defp active_compiled_version(tenant_id) do
    case Storage.get_compilation_status(tenant_id) do
      {:ok, %{active_version: version}} when is_integer(version) -> version
      _none -> nil
    end
  end

  @doc """
  Whether `pipelines`, the maps a compile took, are still what is released:
  a compile that started before a release must not activate. Always true
  with release control off, where a compile takes what is stored.
  """
  @spec compiled_current?(String.t(), [map()]) :: boolean()
  def compiled_current?(tenant_id, pipelines) do
    case {release_control(tenant_id), live_pipelines(tenant_id)} do
      {{:ok, true}, {:ok, live}} ->
        Map.new(live, &{to_string(&1.id), &1.revision}) ==
          Map.new(pipelines, &{to_string(&1["id"]), &1["revision"]})

      {{:ok, false}, _live} ->
        true

      # Unread (logged) is not current: going round again reads the set
      # afresh, and stops there if it still cannot be read.
      _unread ->
        false
    end
  end

  # What the tenant serves today where that is not what is stored: the
  # revisions its active compiled version was built from.
  defp served_revisions(tenant_id) do
    with version when is_integer(version) <- active_compiled_version(tenant_id),
         {:ok, [%{metadata: metadata}]} <-
           CompiledModule.get_module_by_version(tenant_id, version,
             actor: SystemActor.new(),
             tenant: tenant_id
           ),
         %{} = revisions <- metadata["pipeline_revisions"] || metadata[:pipeline_revisions] do
      revisions
    else
      nil ->
        nil

      other ->
        Logger.warning(
          "Compiled version of tenant #{tenant_id} names no revisions (#{inspect(other)}); " <>
            "releasing what is stored"
        )

        nil
    end
  end

  defp create_release(tenant_id, actor, input), do: write_row(:release, tenant_id, actor, input)

  defp write_row(action, tenant_id, actor, input) do
    params =
      input
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put(:tenant_id, tenant_id)

    PipelineRelease
    |> Ash.Changeset.for_create(action, params, actor: actor, tenant: tenant_id)
    |> Ash.create()
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to #{action} pipelines of tenant #{tenant_id}: #{inspect(error)}")

      _released ->
        :ok
    end)
  end

  @doc "The tenant's releases, newest first."
  @spec list(String.t(), term()) :: {:ok, [PipelineRelease.t()]} | {:error, term()}
  def list(tenant_id, actor) do
    PipelineRelease
    |> Ash.Query.sort(number: :desc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to list releases of tenant #{tenant_id}: #{inspect(error)}")

      _listed ->
        :ok
    end)
  end

  @doc """
  Every pipeline of the tenant with what it calls, for
  `calls_outside/2`: `%{id => %{pipeline: pipeline, calls: ids}}`.
  """
  @spec call_graph(String.t(), term()) :: {:ok, map()} | {:error, term()}
  def call_graph(tenant_id, actor) do
    case Ash.read(Pipeline, actor: actor, tenant: tenant_id) do
      {:ok, pipelines} ->
        {:ok,
         Map.new(pipelines, fn pipeline ->
           {to_string(pipeline.id),
            %{
              pipeline: Map.take(pipeline, [:id, :name, :revision, :released_revision]),
              calls: CallTargets.called_ids(pipeline)
            }}
         end)}

      {:error, error} ->
        Logger.error("Failed to read the calls of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  What the chosen pipelines call that is not chosen, each called pipeline
  once: `[%{called: pipeline, by: [name]}]`, by name. A release runs such a
  call against what is live, and its file does not hold the pipeline. A call
  to a pipeline that no longer exists is left to the editor, which marks it.
  """
  @spec calls_outside(map(), Enumerable.t()) :: [map()]
  def calls_outside(graph, chosen) do
    chosen = MapSet.new(chosen, &to_string/1)

    chosen
    |> Enum.flat_map(fn id ->
      case Map.get(graph, id) do
        nil -> []
        %{pipeline: caller, calls: calls} -> Enum.map(calls, &{&1, caller.name})
      end
    end)
    |> Enum.reject(fn {id, _caller} ->
      MapSet.member?(chosen, id) or not is_map_key(graph, id)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {id, callers} ->
      %{called: graph[id].pipeline, by: Enum.sort(callers)}
    end)
    |> Enum.sort_by(& &1.called.name)
  end

  @doc "The tenant's pipelines whose stored revision is not the released one."
  @spec unreleased(String.t(), term()) :: {:ok, [Pipeline.t()]} | {:error, term()}
  def unreleased(tenant_id, actor) do
    Pipeline
    |> Ash.Query.filter(is_nil(released_revision) or revision != released_revision)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to list unreleased pipelines of #{tenant_id}: #{inspect(error)}")

      _listed ->
        :ok
    end)
  end

  # ── The switch and the token ───────────────────────────────────────────

  @doc """
  Turns release control on: what the tenant serves now is released first,
  so nothing changes for traffic at the moment of the switch. That is what
  is stored, or on a compiled tenant the revisions its active version holds.
  """
  @spec turn_on(Tenant.t(), term()) :: {:ok, Tenant.t()} | {:error, term()}
  def turn_on(%Tenant{} = tenant, actor) do
    input = %{name: "Release control turned on", revisions: served_revisions(tenant.id)}

    with {:ok, _release} <- create_release(tenant.id, actor, input) do
      set_control(tenant, true, actor)
    end
  end

  @doc """
  Turns release control off: what is stored goes live, unreleased changes
  included, and the preview token is revoked.
  """
  @spec turn_off(Tenant.t(), term()) :: {:ok, Tenant.t()} | {:error, term()}
  def turn_off(%Tenant{} = tenant, actor) do
    with {:ok, tenant} <- revoke_preview_token(tenant, actor) do
      set_control(tenant, false, actor)
    end
  end

  defp set_control(tenant, control, actor) do
    update_tenant(tenant, :set_release_control, %{release_control: control}, actor)
  end

  @doc """
  A new preview token, replacing the one before: `{:ok, token, tenant}`.
  The token is shown once; only its hash is stored. `opts`: `:hours` until
  it expires (default #{@default_token_hours}).
  """
  @spec new_preview_token(Tenant.t(), term(), keyword()) ::
          {:ok, String.t(), Tenant.t()} | {:error, term()}
  def new_preview_token(%Tenant{} = tenant, actor, opts \\ []) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(@token_bytes), padding: false)
    hours = Keyword.get(opts, :hours, @default_token_hours)

    params = %{
      release_preview_token_hash: hash_token(token),
      release_preview_expires_at: DateTime.add(DateTime.utc_now(), hours * 3600, :second)
    }

    with {:ok, tenant} <- update_tenant(tenant, :set_release_preview, params, actor) do
      {:ok, token, tenant}
    end
  end

  @doc "Revokes the preview token."
  @spec revoke_preview_token(Tenant.t(), term()) :: {:ok, Tenant.t()} | {:error, term()}
  def revoke_preview_token(%Tenant{} = tenant, actor) do
    params = %{release_preview_token_hash: nil, release_preview_expires_at: nil}
    update_tenant(tenant, :set_release_preview, params, actor)
  end

  @doc """
  Aims preview traffic at a ready release, or with nil back at what is saved.
  """
  @spec set_preview_release(Tenant.t(), String.t() | nil, term()) ::
          {:ok, Tenant.t()} | {:error, term()}
  def set_preview_release(%Tenant{} = tenant, release_id, actor) do
    update_tenant(tenant, :set_release_preview, %{release_preview_release_id: release_id}, actor)
  end

  @doc "Sets which proxy users always get the candidates."
  @spec set_preview_proxy_users(Tenant.t(), [String.t()], term()) ::
          {:ok, Tenant.t()} | {:error, term()}
  def set_preview_proxy_users(%Tenant{} = tenant, proxy_user_ids, actor) do
    params = %{release_preview_proxy_user_ids: proxy_user_ids}
    update_tenant(tenant, :set_release_preview, params, actor)
  end

  defp update_tenant(tenant, action, params, actor) do
    result =
      tenant
      |> Ash.Changeset.for_update(action, params, actor: actor)
      |> Ash.update()

    case result do
      {:ok, updated} ->
        refresh_settings(updated)

      {:error, error} ->
        Logger.error("Failed to #{action} of tenant #{tenant.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # `updated` is the caller's struct with this change on it: a page holds one
  # from when it loaded, and caching that would put back a token someone made
  # since. The cache takes the row as it is now.
  defp refresh_settings(updated) do
    case Ash.get(Tenant, updated.id, authorize?: false) do
      {:ok, fresh} ->
        SettingsCache.update_tenant_settings_sync(fresh.id, fresh)

        # The settings first: the other nodes' engines take these in order,
        # and a request after the clear must find them.
        Phoenix.PubSub.broadcast(
          AlterneraProxy.PubSub,
          "pipelines:releases",
          {:release_settings_changed, fresh.id, node()}
        )

        ClearCacheAfterChange.announce(fresh.id)
        {:ok, fresh}

      {:error, error} ->
        Logger.error("Failed to read tenant #{updated.id} back: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Reads the tenant's settings into this node's `SettingsCache`, for a change
  of them made on another node. `preview/2` and `DataRedactor.Scope` read that
  cache per request, so a switch or a token must not wait for its reload.
  """
  @spec reload_settings(String.t()) :: :ok | {:error, term()}
  def reload_settings(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:error, error} ->
        Logger.error("Failed to reload settings of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp hash_token(token), do: Base.encode16(:crypto.hash(:sha256, token), case: :lower)
end
