defmodule AlterneraWeb.Components.ReplayPrepared do
  @moduledoc """
  **Prepared by a pipeline** in Replay (`Components.ReplayModal`): who may
  use it, the private pipelines to pick from and their steps, the preview,
  and the send (`Pipelines.PreparedRequest` does the preparing).

  Behind the tenant's Simulator feature, and Pipelines with it
  (`Alternera.TenantFeatures`).

  ## Who may

  A pipeline can copy any value of the stored request to anywhere, so it can
  show a masked value to whoever wrote it. While the tenant masks anything
  only someone who may see unmasked values may prepare a request
  (`may_prepare?/2`), asked from the stored settings and membership on every
  preview and every send, never from what the page was drawn with.

  ## What leaves this module

  A preview comes back as `t:preview/0`, already masked as the form masks
  (by the name of a header or query parameter, and the body's patterns), so
  no real value waits in the page's process. `send_prepared/1` gives the
  request as `shown`, its secrets still references; the request a secret was
  filled in in (**Direct to upstream**) is seen by the send alone, and an
  error message that would quote it is replaced (`without_secrets/3`).
  """

  use AlterneraWeb, :html

  import AlterneraWeb.AlterneraButton, only: [alternera_button: 1]
  import AlterneraWeb.AlterneraCoreComponents

  require Ash.Query
  require Logger

  alias Alternera.BinarySlice
  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PreparedRequest
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Settings
  alias Alternera.TenantFeatures
  alias Alternera.Testing.AuthHostMatcher
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.ReplayRequest
  alias AlterneraWeb.TestWriteAccess

  # The pause after an edit before the pipeline runs for the preview.
  @pause_ms 300

  # A body is masked whole and its first part shown; a larger one is only
  # said to be there.
  @max_masked_bytes 1_048_576
  @max_shown_bytes 102_400
  @max_body_fields 50

  @type field :: %{
          in: :header | :query | :body,
          name: String.t(),
          path: [String.t() | non_neg_integer()] | nil,
          status: :filled | :redacted | :not_sent | :unknown
        }

  @type preview :: %{
          status: :pending | :ok | :refused,
          message: String.t() | nil,
          request: map() | nil,
          fields: [field()],
          problems: [String.t()]
        }

  # -- who may ---------------------------------------------------------------

  @doc "Whether `tenant_id` has the Simulator on."
  @spec simulator?(String.t() | nil) :: boolean()
  def simulator?(tenant_id),
    do: is_binary(tenant_id) and TenantFeatures.on?(tenant_id, :simulator)

  @doc "Whether Replay offers a pipeline in `tenant_id`: Simulator and Pipelines on."
  @spec offered?(String.t() | nil) :: boolean()
  def offered?(tenant_id),
    do: simulator?(tenant_id) and TenantFeatures.on?(tenant_id, :pipelines)

  @doc "Whether `user` may prepare a request in `tenant_id` now (see the module doc)."
  @spec may_prepare?(term(), String.t()) :: boolean()
  def may_prepare?(user, tenant_id),
    do: not masks_anything?(tenant_id) or MaskingAccess.unmasked?(user, tenant_id)

  @doc "Whether the tenant masks a header, a query parameter or a body pattern."
  @spec masks_anything?(String.t()) :: boolean()
  def masks_anything?(tenant_id) do
    Enum.any?(
      [
        Settings.get_mask_headers(tenant_id),
        Settings.get_mask_query_params(tenant_id),
        Settings.get_mask_body_patterns(tenant_id)
      ],
      &(&1 not in [nil, []])
    )
  end

  @doc "Why `may_prepare?/2` said no, in words."
  @spec not_permitted() :: String.t()
  def not_permitted do
    "This tenant masks values, and a pipeline could show them, so only someone who may see " <>
      "masked values can prepare a request with a pipeline."
  end

  @doc "Why a request set to be prepared is not, when `offered?/1` said no."
  @spec turned_off(String.t() | nil) :: String.t()
  def turned_off(tenant_id) do
    if simulator?(tenant_id),
      do: "Pipelines are turned off for this tenant, so the request was not prepared.",
      else: "The simulator is turned off for this tenant, so the request was not prepared."
  end

  # -- the pipelines ---------------------------------------------------------

  @doc "The tenant's private pipelines as `user` reads them, by name."
  @spec pipelines(term(), String.t()) :: [
          %{id: String.t(), name: String.t(), enabled: boolean()}
        ]
  def pipelines(user, tenant_id) do
    Pipeline
    |> Ash.Query.filter(private == true)
    |> Ash.Query.select([:id, :name, :enabled, :private])
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        for pipeline <- pipelines,
            Private.private?(pipeline),
            do: %{
              id: to_string(pipeline.id),
              name: pipeline.name,
              enabled: pipeline.enabled != false
            }

      {:error, error} ->
        Logger.error(
          "[ReplayPrepared] Private pipelines of tenant #{tenant_id} not read: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  The steps that prepare a request in pipeline `id`, `%{id:, name:, where:,
  value:, note:}`: a step that lists values and where each goes (Set) has a
  row for each, any other the line the flow view says of it (`FlowGraph`).
  `[]` for one that is not read.
  """
  @spec steps(String.t() | nil, term(), String.t()) :: [map()]
  def steps(nil, _user, _tenant_id), do: []

  def steps(id, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} ->
        step_rows(pipeline)

      {:error, error} ->
        Logger.warning(
          "[ReplayPrepared] Pipeline #{id} not read in tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # What `PreparedRequest` runs: Before, and with no pivot the
  # Implementation's own steps.
  defp step_rows(pipeline) do
    %{own: own} = Flow.split(pipeline)

    %{sections: sections} =
      FlowGraph.build(
        %{before: Flow.get(pipeline, :before) ++ own, implementation: [], after: []},
        tenant_id: pipeline.tenant_id
      )

    sections |> Enum.flat_map(& &1.nodes) |> Enum.flat_map(&node_rows/1)
  end

  defp node_rows(node) do
    inner = Enum.flat_map(node.lanes, fn lane -> Enum.flat_map(lane.nodes, &node_rows/1) end)
    own_rows(node) ++ inner
  end

  # By the shape of the settings, as `step_where/1`, whatever the plugin.
  defp own_rows(%{settings: %{"values" => [%{"to" => _} | _] = values}} = node) do
    for {value, index} <- Enum.with_index(values) do
      row(node, index, where(value["to"]), set_value(value))
    end
  end

  defp own_rows(node), do: [row(node, 0, step_where(node), node.summary)]

  defp row(node, index, where, value) do
    %{
      id: "#{node.path}-#{index}",
      name: node.name,
      step_id: node.id,
      where: where,
      value: value,
      note: Map.get(node, :note)
    }
  end

  defp set_value(%{"from" => from}), do: "from the #{where(from) || "value of another place"}"
  defp set_value(%{"value" => value}) when is_binary(value), do: value
  defp set_value(%{"value" => value}), do: inspect(value)
  defp set_value(_row), do: nil

  defp step_where(%{settings: %{} = settings}) do
    targets = for %{"to" => to} <- List.wrap(settings["targets"]), do: to

    [settings["to"], settings["target"] | targets]
    |> Enum.map(&where/1)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      places -> Enum.join(places, ", ")
    end
  end

  defp step_where(_node), do: nil

  defp where(%{"in" => _kind} = settings) do
    case Location.parse(settings) do
      {:ok, location} -> Location.describe(location)
      {:error, _message} -> nil
    end
  end

  defp where(_none), do: nil

  # -- the redacted fields ---------------------------------------------------

  @doc """
  The fields of the stored request that hold the redaction token: the rows
  given (`{:header | :query, name}`), and those of the body, by their path
  in a JSON body, else the body as one.
  """
  @spec redacted_fields([{:header | :query, String.t()}], binary() | nil) :: [field()]
  def redacted_fields(rows, body) do
    heads =
      for {place, name} <- Enum.uniq(rows),
          do: %{in: place, name: name, path: nil, status: :unknown}

    heads ++ redacted_in_body(body)
  end

  defp redacted_in_body(body) do
    cond do
      not is_binary(body) or not token?(body) ->
        []

      match?({:ok, _json}, Jason.decode(body)) ->
        body
        |> Jason.decode!()
        |> token_paths([])
        |> Enum.take(@max_body_fields)
        |> case do
          # In a key, or written with escapes.
          [] -> [whole_body()]
          paths -> Enum.map(paths, &%{in: :body, name: path_text(&1), path: &1, status: :unknown})
        end

      true ->
        [whole_body()]
    end
  end

  defp whole_body, do: %{in: :body, name: "body", path: nil, status: :unknown}

  defp token_paths(%{} = map, path),
    do: Enum.flat_map(map, fn {key, value} -> token_paths(value, [key | path]) end)

  defp token_paths(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> token_paths(value, [index | path]) end)
  end

  defp token_paths(value, path) when is_binary(value),
    do: if(token?(value), do: [Enum.reverse(path)], else: [])

  defp token_paths(_value, _path), do: []

  defp path_text(path) do
    Enum.reduce(path, "", fn
      index, text when is_integer(index) -> "#{text}[#{index}]"
      key, "" -> key
      key, text -> "#{text}.#{key}"
    end)
  end

  @doc "`fields` with what `request`, the one that would be sent, holds in each."
  @spec with_status([field()], map()) :: [field()]
  def with_status([], _request), do: []

  def with_status(fields, request) do
    query = query_pairs(request.url)
    json = if Enum.any?(fields, &(&1.path != nil)), do: decoded(request.body)

    Enum.map(fields, fn field ->
      values =
        case field do
          %{in: :header, name: name} -> header_values(request.headers, name)
          %{in: :query, name: name} -> for {^name, value} <- query, do: value
          %{in: :body, path: nil} -> List.wrap(present(request.body))
          %{in: :body, path: path} -> body_values(json, path, request.body)
        end

      %{field | status: status(values)}
    end)
  end

  defp status([]), do: :not_sent

  defp status(values),
    do: if(Enum.any?(values, &token?/1), do: :redacted, else: :filled)

  defp header_values(headers, name) do
    lower = HeaderUtils.entering_name(name)
    for {header, value} <- headers, HeaderUtils.lower?(header, lower), do: value
  end

  defp query_pairs(url) do
    URI.query_decoder(URI.parse(url).query || "") |> Enum.to_list()
  rescue
    error in [ArgumentError, URI.Error] ->
      # The query is not logged: it may hold a credential.
      Logger.warning("[ReplayPrepared] A query does not decode: #{inspect(error.__struct__)}")
      []
  end

  defp decoded(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, json} -> {:ok, json}
      {:error, _not_json} -> :error
    end
  end

  defp decoded(_none), do: :error

  # A body that is no longer JSON is judged whole.
  defp body_values(:error, _path, body), do: List.wrap(present(body))

  defp body_values({:ok, json}, path, _body) do
    path
    |> Enum.reduce_while(json, fn
      key, %{} = map when is_map_key(map, key) -> {:cont, Map.fetch!(map, key)}
      index, list when is_list(list) and is_integer(index) -> {:cont, Enum.at(list, index)}
      _key, _other -> {:halt, nil}
    end)
    |> case do
      nil -> []
      value when is_binary(value) -> [value]
      value -> [inspect(value)]
    end
  end

  defp present(body) when body in [nil, ""], do: nil
  defp present(body), do: body

  defp token?(text), do: String.contains?(text, DataRedactor.redacted_value())

  # -- the preview -----------------------------------------------------------

  @doc "What is sent as recorded, or as edited, as the preview shows it."
  @spec recorded(map(), [field()], map()) :: preview()
  def recorded(request, fields, mask) do
    %{
      status: :ok,
      message: nil,
      request: display(request, mask),
      fields: with_status(fields, request),
      problems: []
    }
  end

  @doc "The preview while the pipeline runs for the first one."
  @spec pending([field()]) :: preview()
  def pending(fields),
    do: %{status: :pending, message: nil, request: nil, fields: fields, problems: []}

  @doc "A preview that shows nothing, with why."
  @spec refused(String.t(), [field()], [String.t()]) :: preview()
  def refused(message, fields \\ [], problems \\ []) do
    %{status: :refused, message: message, request: nil, fields: fields, problems: problems}
  end

  @doc """
  The dry run, for a task: waits out a burst of edits (the next one kills
  the task), asks `may_prepare?/2`, prepares and masks. `{:ok, preview}`, or
  `:not_permitted`.
  """
  @spec preview(map()) :: {:ok, preview()} | :not_permitted
  def preview(%{fields: fields, tenant_id: tenant_id} = asked) do
    Process.sleep(@pause_ms)

    guarded(
      fn ->
        # The role that may replay, too: the pipeline runs, if dry.
        access = TestWriteAccess.check(asked.user, tenant_id)

        cond do
          access != :granted ->
            TestWriteAccess.log_refusal("Replay preview", asked.user, tenant_id, access)
            {:ok, refused(TestWriteAccess.refusal_message(access, "replay a request"), fields)}

          may_prepare?(asked.user, tenant_id) ->
            prepared_preview(asked)

          true ->
            Logger.warning(
              "[ReplayPrepared] Refused a preview: user #{inspect(user_id(asked.user))} may not " <>
                "see unmasked data in tenant #{tenant_id}"
            )

            :not_permitted
        end
      end,
      fn -> {:ok, refused("The preview failed unexpectedly.", fields)} end
    )
  end

  defp prepared_preview(%{fields: fields} = asked) do
    case prepare(asked, dry_run: true) do
      {:ok, %{shown: shown, steps: steps}} ->
        {:ok,
         %{
           status: :ok,
           message: nil,
           request: display(shown, asked.mask),
           fields: with_status(fields, shown),
           problems: problems(steps)
         }}

      {:error, refusal} ->
        {:ok, refused(refusal.message, fields, problems(refusal.steps))}
    end
  end

  defp prepare(asked, opts) do
    opts =
      [tenant_id: asked.tenant_id, actor: asked.user, environment_id: asked.environment_id] ++
        opts

    with {:ok, prepared} <- PreparedRequest.prepare(asked.request, asked.pipeline_id, opts) do
      {:ok,
       %{
         prepared
         | request: follow_host(prepared.request, asked.request),
           shown: follow_host(prepared.shown, asked.request)
       }}
    end
  end

  # As an edit of the URL does in the form: a Host header that named the
  # host the URL had names the one the pipeline gave it.
  defp follow_host(%{url: url} = request, %{url: url}), do: request

  defp follow_host(request, before) do
    rows = for {name, value} <- request.headers, do: %{key: name, value: value}

    {rows, _authority} =
      ReplayModal.follow_host(rows, ReplayModal.url_authority(before.url), request.url)

    %{request | headers: for(row <- rows, do: {row.key, row.value})}
  end

  defp user_id(nil), do: nil
  defp user_id(user), do: Map.get(user, :id)

  defp problems(steps) do
    for %{outcome: :failed} = step <- steps do
      "#{Map.get(step, :id) || Map.get(step, :plugin)}: #{Map.get(step, :error) || "failed"}"
    end
  end

  # `mask` is what the form masks by: `%{enabled:, headers:, query_params:,
  # tenant_id:}`.
  defp display(request, mask) do
    %{
      method: request.method,
      url: masked_url(request.url, mask),
      headers:
        for {name, value} <- request.headers do
          if DataMasker.config_masked_key?(name, mask.enabled, mask.headers),
            do: {name, DataMasker.mask_value()},
            else: {name, value}
        end,
      body: display_body(request.body, mask.tenant_id)
    }
  end

  defp masked_url(url, %{enabled: true, query_params: names}),
    do: DataMasker.replace_query_values(url, names, DataMasker.mask_value())

  defp masked_url(url, _mask), do: url

  defp display_body(body, _tenant_id) when body in [nil, ""], do: :none

  defp display_body(body, tenant_id) do
    cond do
      not String.valid?(body) -> {:binary, byte_size(body)}
      byte_size(body) > @max_masked_bytes -> {:large, byte_size(body)}
      true -> body |> DataMasker.mask_body(tenant_id) |> cut()
    end
  end

  defp cut(text) when byte_size(text) <= @max_shown_bytes, do: {:text, text, false}

  defp cut(text) do
    # Up to 3 bytes less, not to end inside a character; detached, so the
    # page does not hold the whole body for its first part.
    shown =
      Enum.find_value(0..3, "", fn drop ->
        part = binary_part(text, 0, @max_shown_bytes - drop)
        if String.valid?(part), do: part
      end)

    {:text, BinarySlice.detach(shown), true}
  end

  # -- the send --------------------------------------------------------------

  @doc """
  Prepares and sends, for a task: `{:prepared, shown, result}`, `shown` the
  request that was sent (nil when none was) and `result` as
  `ReplayExecutor.replay/2` gives it. The caller has asked `may_prepare?/2`.

  Nothing is sent when the pipeline fails or answers, when what it left
  still holds a redacted value in a header or the URL, or when the body
  could not go as it was recorded and still is as it was. Re-authorizing
  comes after the pipeline, by the profile of the prepared URL, which must
  be the one the form showed: a token goes nowhere else.

  A request with a secret in it goes by the proxy in this app
  (`:in_app` with its `:secret_token`), or, direct to the upstream, has it
  filled in here. Its body goes uncompressed, since a reference inside a
  compressed body could not be filled in.
  """
  @spec send_prepared(map()) ::
          {:prepared, map() | nil, {:ok, map()} | {:error, String.t()}}
  def send_prepared(asked) do
    guarded(
      fn -> prepare_and_send(asked) end,
      fn -> {:prepared, nil, {:error, "Replay failed unexpectedly"}} end
    )
  end

  defp prepare_and_send(asked) do
    with {:ok, prepared} <- prepared(asked),
         {:ok, profile} <- auth_profile(asked, prepared),
         :ok <- sendable(asked, prepared, profile),
         {:ok, headers} <-
           ReplayModal.resolve_outgoing_headers(
             profile != nil,
             profile,
             asked.tenant_id,
             prepared.request.headers,
             trace_id: asked.trace_id,
             environment_id: asked.environment_id
           ),
         {:ok, headers, body} <- wire(asked, prepared, headers),
         request = %{prepared.request | headers: headers, body: body},
         {:ok, outgoing} <- outgoing(asked, request, prepared.secret_token) do
      {:prepared, prepared.shown, dispatch(asked, outgoing, request, prepared.secret_token)}
    else
      {:error, message} -> {:prepared, nil, {:error, message}}
    end
  end

  defp prepared(asked) do
    case prepare(asked, []) do
      {:ok, prepared} -> {:ok, prepared}
      {:error, %{message: message}} -> {:error, message <> " Nothing was sent."}
    end
  end

  # nil profile: the form showed none, or re-authorizing is off.
  defp auth_profile(%{profile: nil}, _prepared), do: {:ok, nil}

  defp auth_profile(%{profile: %{id: id, name: name}} = asked, prepared) do
    url = prepared.shown.url

    asked_for = [url | written_host(asked, prepared)]
    answers = for url <- asked_for, do: {url, AuthHostMatcher.match_url(asked.tenant_id, url)}

    case Enum.find(answers, fn {_url, answer} -> not match?({:ok, %{id: ^id}}, answer) end) do
      nil ->
        {_url, answer} = hd(answers)
        answer

      {url, other} ->
        host = AuthHostMatcher.host_of(url)
        found = if other == :nomatch, do: "none", else: "another"

        Logger.warning(
          "[ReplayPrepared] Not sent: the pipeline's host #{inspect(host)} matches #{found}, " <>
            "not auth profile #{id}"
        )

        {:error,
         "The pipeline sends the request to #{host || "no host"}, which the authorization " <>
           "profile #{name} is not for, so nothing was sent. Uncheck Re-authorize to send it."}
    end
  end

  # A Host header decides where an HTTP/1.1 request arrives, so one the
  # pipeline wrote must be the profile's too, as a URL.
  defp written_host(asked, prepared) do
    written = header_values(prepared.shown.headers, "host")

    if written == header_values(asked.request.headers, "host"),
      do: [],
      else: Enum.map(written, &"#{URI.parse(prepared.shown.url).scheme}://#{&1}/")
  end

  defp sendable(asked, prepared, profile) do
    with :ok <- nothing_redacted(prepared.shown, profile),
         :ok <- finished_url(asked, prepared.shown.url),
         do: whole_body(asked, prepared.shown.body)
  end

  # Re-authorizing writes Authorization after this.
  defp nothing_redacted(%{url: url, headers: headers}, profile) do
    held =
      for {name, value} <- headers,
          token?(value),
          profile == nil or not HeaderUtils.lower?(name, "authorization"),
          do: name

    case if(url_token?(url), do: held ++ ["the URL"], else: held) do
      [] ->
        :ok

      held ->
        {:error,
         "Still redacted after the pipeline, so not sent: #{Enum.join(Enum.uniq(held), ", ")}."}
    end
  end

  defp finished_url(asked, url) do
    if asked.new_url? and ReplayRequest.unfinished_url?(url),
      do:
        {:error,
         "The URL is not one a request can go to: it needs an http or https host, and no " <>
           "placeholder such as <host> or {id} left in it."},
      else: :ok
  end

  defp whole_body(asked, body) do
    cond do
      asked.body_problem == :redacted and token?(body || "") ->
        {:error, "The body still holds redacted values after the pipeline, so nothing was sent."}

      asked.body_problem in [:cut, :not_kept] and same_body?(body, asked.request.body) ->
        {:error,
         "The stored copy does not hold the whole body, and the pipeline did not write one, " <>
           "so nothing was sent."}

      asked.body_problem == :not_recorded and same_body?(body, asked.request.body) ->
        # With no body its steps that write one do not run.
        {:error, "This request's body was not recorded: write one, or clear it."}

      true ->
        :ok
    end
  end

  # As the recording writes the token in a query, or encoded.
  defp url_token?(url) do
    token = DataRedactor.redacted_value()

    token?(url) or
      String.contains?(String.upcase(url), String.upcase(URI.encode_www_form(token)))
  end

  defp same_body?(one, other), do: (one || "") == (other || "")

  # The pipeline works on the decompressed body, so one it wrote is
  # decompressed whatever the stored one was.
  defp wire(asked, prepared, headers) do
    body = prepared.request.body

    decompressed? =
      asked.body_decompressed or not same_body?(body, asked.request.body)

    cond do
      not decompressed? ->
        {:ok, headers, body}

      prepared.secret_token != nil ->
        {:ok,
         Enum.reject(headers, fn {name, _} -> HeaderUtils.lower?(name, "content-encoding") end),
         body}

      true ->
        with {:ok, body} <- ReplayModal.outgoing_wire_body(body, headers, true),
             do: {:ok, headers, body}
    end
  end

  defp outgoing(%{mode: :direct} = asked, request, token) when is_binary(token) do
    case PreparedRequest.resolve(
           %{request: request, shown: request, secret_token: token, steps: []},
           asked.tenant_id,
           asked.environment_id
         ) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, message} -> {:error, WireSecrets.unstamp(message)}
    end
  end

  defp outgoing(_asked, request, _token), do: {:ok, request}

  defp dispatch(asked, outgoing, request, token) do
    asked.attrs
    |> Map.merge(outgoing)
    |> with_token(asked, token)
    |> ReplayExecutor.replay()
    |> without_secrets(outgoing, request)
  end

  defp with_token(attrs, %{mode: :proxy} = asked, token) when is_binary(token) do
    Map.merge(attrs, %{
      in_app: true,
      secret_token: token,
      environment: {:chosen, asked.environment_id}
    })
  end

  defp with_token(attrs, _asked, _token), do: attrs

  # A transport's message can quote the header it refused, and the host it
  # did not reach: one that quotes a value a secret was filled in in says
  # less. References are shown as a setting writes them.
  defp without_secrets({:ok, response}, _outgoing, _request), do: {:ok, response}

  defp without_secrets({:error, message}, outgoing, request) do
    filled =
      for {text, was} <- Enum.zip(texts(outgoing), texts(request)), text != was, do: text

    if Enum.any?(filled, &quoted?(message, &1)),
      do: {:error, "The request could not be sent with the value a secret filled in."},
      else: {:error, WireSecrets.unstamp(message)}
  end

  defp texts(%{url: url, headers: headers, body: body}) do
    uri = URI.parse(url)
    values = Enum.map(headers, &elem(&1, 1))
    [url, uri.host || "", uri.path || "", uri.query || "", body || "" | values]
  end

  defp quoted?(_message, ""), do: false

  defp quoted?(message, text) do
    escaped = text |> inspect(printable_limit: :infinity) |> String.trim("\"")
    String.contains?(message, text) or String.contains?(message, escaped)
  end

  # What raises here holds the request, so its message and arguments stay out
  # of the log.
  defp guarded(fun, otherwise) do
    fun.()
  catch
    kind, reason ->
      what = if is_exception(reason), do: inspect(reason.__struct__), else: inspect(kind)

      Logger.error(
        "[ReplayPrepared] #{what} while preparing a request\n" <> stacktrace(__STACKTRACE__)
      )

      otherwise.()
  end

  defp stacktrace(entries) do
    entries
    |> Enum.map(fn
      {module, fun, args, location} when is_list(args) -> {module, fun, length(args), location}
      entry -> entry
    end)
    |> Exception.format_stacktrace()
  end

  # -- drawing ---------------------------------------------------------------

  attr :id, :string, required: true
  attr :mode, :atom, required: true
  attr :permitted, :boolean, required: true
  attr :off, :string, default: nil, doc: "why no pipeline prepares, on a request set to be"
  attr :target, :any, required: true

  @doc "As recorded or Prepared by a pipeline."
  def mode_control(assigns) do
    ~H"""
    <div id={@id} class="mt-3">
      <div class="alternera-segmented" role="radiogroup" aria-label="How the request is made">
        <button
          :for={{mode, label} <- [as_recorded: "As recorded", prepared: "Prepared by a pipeline"]}
          type="button"
          id={"#{@id}-#{mode}"}
          role="radio"
          aria-checked={to_string(@mode == mode)}
          disabled={mode == :prepared and not @permitted}
          aria-describedby={if(mode == :prepared and not @permitted, do: "#{@id}-reason")}
          phx-click="set_request_mode"
          phx-value-mode={mode}
          phx-target={@target}
          class="alternera-segment px-3"
        >
          {label}
        </button>
      </div>
      <p :if={!@permitted} id={"#{@id}-reason"} class="mt-1 text-xs text-gray-600 dark:text-gray-300">
        {@off || not_permitted()}
      </p>
      <p
        :if={@mode == :as_recorded}
        id={"#{@id}-text"}
        class="mt-1 text-xs text-gray-600 dark:text-gray-300"
      >
        The same request every time.
        <span :if={@permitted}>
          Choose Prepared by a pipeline to change it on each send.
        </span>
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :pipelines, :list, required: true
  attr :pipeline_id, :string, required: true
  attr :steps, :list, required: true
  attr :gone, :boolean, required: true, doc: "a saved request whose pipeline was deleted"

  @doc "The pipeline that prepares the request and its steps; inside the request's form."
  def pipeline_box(assigns) do
    assigns =
      assign(assigns, :picked, Enum.find(assigns.pipelines, &(&1.id == assigns.pipeline_id)))

    ~H"""
    <div id={@id} class="alternera-card mt-3 p-3 space-y-3">
      <div class="flex flex-wrap items-center gap-2 text-sm">
        <label class="flex min-w-0 items-center gap-2">
          <span class="text-gray-600 dark:text-gray-300">Pipeline</span>
          <select
            id={"#{@id}-select"}
            name="prepare_pipeline"
            class="alternera-input-sm max-w-72 font-medium"
          >
            <option value="" selected={@picked == nil}>Choose a pipeline</option>
            <option
              :for={pipeline <- @pipelines}
              value={pipeline.id}
              selected={pipeline.id == @pipeline_id}
              disabled={!pipeline.enabled and pipeline.id != @pipeline_id}
            >
              {pipeline.name}{if !pipeline.enabled, do: " (switched off)"}
            </option>
          </select>
        </label>
        <.alternera_badge :if={@picked} id={"#{@id}-private"} color="gray">Private</.alternera_badge>
        <.link
          :if={@picked}
          id={"#{@id}-open"}
          navigate={FlowComponents.flow_path(@picked.id, nil, edit: true)}
          data-workbench-open={FlowComponents.workbench_key(@picked.id, nil, edit: true)}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Open in the pipeline editor
        </.link>
        <.link
          id={"#{@id}-new"}
          navigate={FlowComponents.new_flow_path()}
          data-workbench-open={FlowComponents.new_workbench_key()}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          title="Switch the new pipeline to Private in the editor to pick it here"
        >
          New pipeline
        </.link>
      </div>

      <.callout
        :if={!@picked && (@gone || @pipeline_id)}
        id={"#{@id}-gone"}
        kind={:warning}
        size={:sm}
      >
        The pipeline that prepared this request no longer exists, or you may not read it.
        Choose another: the request is not sent until then.
      </.callout>
      <.callout
        :if={@picked && !@picked.enabled}
        id={"#{@id}-off"}
        kind={:warning}
        size={:sm}
      >
        {@picked.name} is switched off, so the request is not sent.
      </.callout>
      <p
        :if={@pipelines == []}
        id={"#{@id}-none"}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        There is no private pipeline yet. Choose New pipeline, switch it to Private in the
        editor and save it.
      </p>

      <div :if={@picked} class="overflow-x-auto">
        <table id={"#{@id}-steps"} class="alternera-table alternera-table-compact text-sm">
          <thead>
            <tr>
              <th>Step</th>
              <th>Where</th>
              <th>Value</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={step <- @steps}>
              <td title={step.step_id}>
                {step.name}{if step.note, do: " (#{step.note})"}
              </td>
              <td>{step.where}</td>
              <td class="break-words">{step.value}</td>
            </tr>
            <tr :if={@steps == []}>
              <td colspan="3">No steps: the request is sent as recorded.</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p class="text-xs text-gray-600 dark:text-gray-300">
        The pipeline's request section runs on the recorded request just before it is sent.
        What its steps leave alone is sent as recorded.
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :fields, :list, required: true
  attr :reauthorize, :boolean, required: true, doc: "whether a token replaces Authorization"

  @doc "The fields the recording redacted, and what the request that is sent holds in them."
  def redacted_list(assigns) do
    assigns = update(assigns, :fields, &reauthorized(&1, assigns.reauthorize))

    ~H"""
    <div :if={@fields != []} id={@id} class="mt-3 text-sm">
      <p class="font-medium text-gray-700 dark:text-gray-200">Redacted in the recording</p>
      <ul class="mt-1 space-y-1">
        <li
          :for={{field, index} <- Enum.with_index(@fields)}
          id={"#{@id}-#{index}"}
          data-status={field.status}
          class="flex flex-wrap items-center gap-2"
        >
          <span class="text-xs text-gray-600 dark:text-gray-300">{place(field.in)}</span>
          <span class="font-mono text-xs break-all text-gray-900 dark:text-white">{field.name}</span>
          <.alternera_badge color={status_colour(field.status)}>
            {status_word(field.status)}
          </.alternera_badge>
        </li>
      </ul>
    </div>
    """
  end

  defp reauthorized(fields, false), do: fields

  defp reauthorized(fields, true) do
    Enum.map(fields, fn field ->
      if field.in == :header and HeaderUtils.lower?(field.name, "authorization"),
        do: %{field | status: :reauthorized},
        else: field
    end)
  end

  defp place(:header), do: "Header"
  defp place(:query), do: "Query"
  defp place(:body), do: "Body"

  defp status_colour(status) when status in [:filled, :reauthorized], do: "sky"
  defp status_colour(:redacted), do: "orange"
  defp status_colour(_other), do: "gray"

  defp status_word(:filled), do: "Filled in"
  defp status_word(:reauthorized), do: "Re-authorized"
  defp status_word(:redacted), do: "Still redacted"
  defp status_word(:not_sent), do: "Not sent"
  defp status_word(:unknown), do: "Redacted"

  attr :id, :string, required: true
  attr :mode, :atom, required: true
  attr :note, :string, required: true
  attr :reauthorize, :boolean, required: true
  attr :preview, :map, required: true
  attr :loading, :boolean, required: true
  attr :target, :any, required: true

  @doc "What will be sent, in place of the response."
  def preview_panel(assigns) do
    ~H"""
    <div id={@id} class="flex-1 min-h-0 overflow-y-auto space-y-3" aria-busy={to_string(@loading)}>
      <div class="flex flex-wrap items-center gap-2">
        <p id={"#{@id}-note"} class="text-xs text-gray-600 dark:text-gray-300">
          {@note}
          <span :if={@reauthorize}>Re-authorize replaces Authorization when it is sent.</span>
        </p>
        <.alternera_button
          :if={@mode == :prepared}
          id={"#{@id}-refresh"}
          type="button"
          variant="secondary"
          size="xs"
          phx-click="refresh_preview"
          phx-target={@target}
          disabled={@loading}
          class="ml-auto"
        >
          {if @loading, do: "Refreshing…", else: "Refresh"}
        </.alternera_button>
      </div>

      <.callout
        :if={@preview && @preview.status == :refused}
        id={"#{@id}-refused"}
        kind={:warning}
        size={:sm}
      >
        <:title>Nothing will be sent</:title>
        {@preview.message}
      </.callout>

      <.callout
        :if={@preview && @preview.problems != []}
        id={"#{@id}-problems"}
        kind={:warning}
        size={:sm}
      >
        <:title>Steps that failed</:title>
        <ul class="list-disc pl-5">
          <li :for={problem <- @preview.problems}>{problem}</li>
        </ul>
      </.callout>

      <div :if={@preview && @preview.request} id={"#{@id}-request"} class="space-y-3">
        <p class="font-mono text-sm break-all text-gray-900 dark:text-white">
          <span class="font-semibold">{@preview.request.method}</span>
          <span id={"#{@id}-url"}>{@preview.request.url}</span>
        </p>
        <div id={"#{@id}-headers"}>
          <.alternera_detail_list layout="inline" size="xs" label_width="w-44">
            <:item
              :for={{name, value} <- @preview.request.headers}
              label={name}
              class="font-mono break-all"
            >
              {value}
            </:item>
          </.alternera_detail_list>
        </div>
        <.preview_body id={"#{@id}-body"} body={@preview.request.body} />
      </div>

      <p
        :if={@preview && @preview.status == :pending}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        Preparing the request…
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :body, :any, required: true

  defp preview_body(%{body: {:text, _text, _cut?}} = assigns) do
    ~H"""
    <pre
      id={@id}
      phx-no-format
      class="rounded-md border border-gray-200 dark:border-gray-700 p-3 text-xs font-mono whitespace-pre-wrap break-words text-gray-900 dark:text-gray-100"
    >{elem(@body, 1)}</pre>
    <p :if={elem(@body, 2)} class="text-xs text-gray-600 dark:text-gray-300">
      Only the first part of the body is shown.
    </p>
    """
  end

  defp preview_body(assigns) do
    ~H"""
    <p id={@id} class="text-xs text-gray-600 dark:text-gray-300">{body_text(@body)}</p>
    """
  end

  defp body_text(:none), do: "No body"

  defp body_text({:binary, size}),
    do: "Binary body, #{AlterneraWeb.CoreComponents.format_bytes(size)}"

  defp body_text({:large, size}),
    do: "Body too large to show, #{AlterneraWeb.CoreComponents.format_bytes(size)}"
end
