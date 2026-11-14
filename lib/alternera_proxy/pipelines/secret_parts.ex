defmodule AlterneraProxy.Pipelines.SecretParts do
  @moduledoc """
  Which parts of an exchange a pipeline step can leave a stamped secret
  reference in (`Pipelines.WireSecrets`), decided when the step is
  prepared (`Pipelines.Runner.prepare/2`) from its plugin, its settings and
  its direction, so no text is searched while the exchange runs.

  Two lists per step:

    * `secret` — the parts the step's own `{{secret.NAME}}` references can
      land in: `[]` for a step whose settings name no secret, and for the
      plugins that never stamp one (Respond and Fail, which keep secrets
      away from the client, a response-direction Rewrite, a Request step,
      whose references go into its call, not this exchange);
    * `writes` — every part the step can write, whatever it writes there:
      once a secret is in the exchange, a step that copies a value (a
      Transform from a header into the body, a Rewrite from a variable)
      can carry its stamp anywhere it writes.

  The runner adds a step's `secret` parts to the exchange's `secrets`
  when the step runs with the exchange's token, and its `writes` parts
  when `secrets` already holds one (`ExchangeMetadata`). Both are
  supersets of what one run does: a part a step could have written but
  did not costs a scan of an exchange that holds no stamp; a part missed
  would record a token. A plugin this module does not know writes every
  part of its direction and the variables, unless its plugin says which it
  writes (`Plugin.Provisional.Analysis.writes/2`); it then stamps a
  reference in all of those, unless it says it holds none
  (`secret_references?/1`) and its settings reference no secret.
  """

  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Plugin.Provisional.Analysis

  @request_parts [:url, :request_headers, :request_body]
  @response_parts [:response_headers, :response_body]

  @typedoc "A step's parts: see the moduledoc."
  @type t :: %{secret: [atom()], writes: [atom()]}

  # The plugins this module has a rule for. A plugin missing here answers
  # for itself (`Plugin.Provisional.Analysis.writes/2`), or writes every part
  # (fail-safe); `SecretPartsTest` fails for an installed plugin that does
  # neither, until someone decides its parts.
  @known ~w(rewrite transform script map request respond fail configuration authorize assert_caller call for_each return throttle rate_limit circuit_breaker close continue upstream store)

  @doc "The plugin ids this module has a rule of their own for."
  @spec known_plugins() :: [String.t()]
  def known_plugins, do: @known

  @doc """
  The parts of a step of plugin `id`, with stored `settings`, in
  `direction` (`"request"`, `"response"`, or nil for both), whose settings
  hold the tenant-variable references `refs` (`Runner.var_refs/2`, or
  `:unknown`).
  """
  @spec of(String.t(), map(), String.t() | nil, TenantVars.refs() | :unknown) :: t()
  def of(id, settings, direction, refs) when id in @known do
    writes = writes(id, settings, direction)
    %{secret: secret(id, settings, direction, refs, writes), writes: writes}
  end

  def of(id, settings, direction, refs) do
    case StepAnalysis.writes(%{"plugin" => id, "settings" => settings}, direction) do
      nil ->
        writes = direction_parts(direction) ++ [:variables]
        %{secret: writes, writes: writes}

      writes ->
        %{secret: plugin_secret(id, settings, refs, writes), writes: writes}
    end
  end

  # A plugin that says what it writes and that its settings hold no secret
  # reference stamps none, unless the templates the runner resolves for it
  # name one. One that does not say may reach a secret without a template (a
  # plugin that says `tenant_vars: true` gets the exchange's token whatever its
  # settings hold). A secret in a field declared `reveal: true` does not
  # count: the step reads its value to use in-process (a signing key,
  # `Plugin.Secret.reveal/3`) and writes it nowhere.
  defp plugin_secret(id, settings, refs, writes) do
    cond do
      StepAnalysis.secret_references?(id, settings, true) -> writes
      refs == :unknown -> writes
      match?(%{secret: [_ | _]}, refs) and written_secret?(id, settings) -> writes
      true -> []
    end
  end

  # Whether the step's secret references reach beyond its `reveal: true`
  # fields: with none of those set, the references stand as given;
  # otherwise a template outside them must name a secret. True when the
  # plugin cannot be asked.
  defp written_secret?(id, settings) do
    with {:ok, module} <- StepKinds.fetch(id),
         true <- function_exported?(module, :templates, 1),
         [_ | _] = revealed <- revealed_texts(module, settings) do
      module.templates(settings)
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(&1 in revealed))
      |> TenantVars.refs_in()
      |> Map.fetch!(:secret)
      |> Kernel.!=([])
    else
      _none_revealed -> true
    end
  end

  defp revealed_texts(module, settings) do
    for %{reveal: true, key: key} <- module.settings_schema(),
        text = Map.get(settings, key),
        is_binary(text),
        do: text
  end

  @doc """
  The parts a prepared step of an older build carries no list for (a
  pipelines module compiled before the lists existed): every part, as for a
  plugin this module does not know.
  """
  @spec unknown() :: t()
  def unknown do
    all = @request_parts ++ @response_parts ++ [:variables]
    %{secret: all, writes: all}
  end

  @doc """
  The parts a Request step's call carries stamped references in, from the
  step's URL template `url`, its `header_values`, its body `source` (a
  `Plugin.Location`, nil for no body) and the parts of the calling
  exchange that hold one (`exchange_parts`):

    * the URL when it names a secret, or holds a `${…}` template while the
      exchange holds a reference anywhere;
    * the headers the same way, by any of `header_values`;
    * the body when `source` reads a part that holds one (`query` and
      `path` read the URL, `vars` the variables), or a place this module
      does not map to a part (a step output, an input, the context, the
      error) while the exchange holds one anywhere. The body is the value
      at `source` as it is, never a template: it holds a reference only if
      that value does.

  A `${…}` template may read the variables, a step output, an input, the
  context, the error or the URL, and a value it substitutes is searched
  by the templates after it (`HttpUtils.resolve_variables/2`), so a URL or
  header template is taken to read every part. The exchange's other parts
  go on as they are.
  """
  @spec of_call(String.t() | nil, [String.t()], map() | nil, [atom()]) :: [atom()]
  def of_call(url, header_values, source, exchange_parts) do
    held? = exchange_parts != []

    parts = [
      url: secret_ref?(url) or (held? and template?(url)),
      request_headers:
        Enum.any?(header_values, &secret_ref?/1) or
          (held? and Enum.any?(header_values, &template?/1)),
      request_body: source_holds?(source, exchange_parts)
    ]

    Enum.uniq((exchange_parts -- @request_parts) ++ for({part, true} <- parts, do: part))
  end

  # ── secret ─────────────────────────────────────────────────────────────

  # A Store step refuses a secret reference in its templates: a store
  # outlives the exchange whose token a stamp is tied to (`Plugins.Store`).
  defp secret(id, _settings, _direction, _refs, _writes)
       when id in [
              "respond",
              "fail",
              "request",
              "return",
              "throttle",
              "rate_limit",
              "circuit_breaker",
              "close",
              "async",
              "continue",
              "upstream",
              "store"
            ],
       do: []

  # Authorize takes no template: the token it writes is the value itself,
  # kept out of the recording by the `redact_headers` directive it returns
  # (`Plugins.Authorize`), never a stamped reference.
  defp secret("authorize", _settings, _direction, _refs, _writes), do: []
  # Its settings resolve no template: the audience is sent as written.
  defp secret("assert_caller", _settings, _direction, _refs, _writes), do: []

  # The callee's result may hold what its steps stamped: every part the
  # Call writes it to.
  defp secret(id, _settings, _direction, _refs, writes) when id in ["call", "for_each"],
    do: writes

  defp secret("rewrite", _settings, "response", _refs, _writes), do: []

  defp secret("rewrite", settings, _direction, _refs, _writes) do
    for %{} = rewrite <- List.wrap(Map.get(settings, "rewrites")),
        Enum.any?(rewrite_values(rewrite), &secret_ref?/1),
        uniq: true,
        do: rewrite_part(Map.get(rewrite, "type"))
  end

  defp secret("script", settings, _direction, _refs, writes),
    do: if(StepAnalysis.secret_references?("script", settings), do: writes, else: [])

  defp secret(_id, _settings, _direction, :unknown, writes), do: writes
  defp secret(_id, _settings, _direction, %{secret: []}, _writes), do: []
  defp secret(_id, _settings, _direction, _refs, writes), do: writes

  # ── writes ─────────────────────────────────────────────────────────────

  defp writes(id, _settings, _direction)
       when id in [
              "respond",
              "fail",
              "configuration",
              "return",
              "throttle",
              "rate_limit",
              "circuit_breaker",
              "close",
              "async",
              "continue",
              "upstream"
            ],
       do: []

  # Its To rows (`Constructs.Call`).
  defp writes(id, settings, _direction) when id in ["call", "for_each"],
    do: Enum.uniq(row_parts(settings))

  # The request's Authorization header (`Plugins.Authorize`).
  defp writes("authorize", _settings, _direction), do: [:request_headers]
  defp writes("assert_caller", _settings, _direction), do: [:request_headers]

  defp writes("rewrite", _settings, "response"), do: [:response_headers]

  defp writes("rewrite", settings, _direction) do
    for %{} = rewrite <- List.wrap(Map.get(settings, "rewrites")),
        uniq: true,
        do: rewrite_part(Map.get(rewrite, "type"))
  end

  defp writes(id, settings, direction) when id in ["transform", "script", "map"] do
    own =
      case Map.get(settings, "target") do
        %{"in" => kind} -> List.wrap(Analysis.location_part(kind))
        _none -> [own_body(direction)]
      end

    Enum.uniq(List.flatten(own) ++ row_parts(settings) ++ [:variables])
  end

  defp writes(id, settings, _direction) when id in ["request", "store"],
    do: Enum.uniq(row_parts(settings) ++ [:variables])

  defp writes(_id, _settings, direction), do: direction_parts(direction) ++ [:variables]

  # ── helpers ────────────────────────────────────────────────────────────

  defp row_parts(settings), do: Analysis.target_parts(settings)

  defp rewrite_values(rewrite) do
    for key <- ~w(add set modify),
        %{} = values <- [Map.get(rewrite, key)],
        {_name, value} <- values,
        do: value
  end

  # Every request rewrite but a header one changes the URL: `path`,
  # `rewrite`, `query`, `rewrite_host`, `rewrite_url` and `protocol`
  # (`Plugins.Rewrite`). A new kind of rewrite is counted as the URL
  # until it gets a part of its own here.
  defp rewrite_part("headers"), do: :request_headers
  defp rewrite_part(_url_or_query), do: :url

  defp secret_ref?(text) when is_binary(text),
    do: String.contains?(text, "{{secret.") and TenantVars.refs(text).secret != []

  defp secret_ref?(_text), do: false

  defp template?(text), do: is_binary(text) and String.contains?(text, "${")

  # The part a Request step's body source reads (`Plugin.Location`), nil
  # for one that holds no text a step wrote (the response status). A kind
  # missing here (a step output, an input, the context, the error, a new
  # kind) may hold a reference from any part.
  @source_parts %{
    query: :url,
    path: :url,
    url: :url,
    method: :url,
    upstream: :url,
    request_headers: :request_headers,
    request_body: :request_body,
    response_headers: :response_headers,
    response_body: :response_body,
    vars: :variables,
    response_status: nil
  }

  defp source_holds?(nil, _exchange_parts), do: false
  defp source_holds?(_source, []), do: false

  defp source_holds?(%{in: kind}, exchange_parts) do
    case Map.fetch(@source_parts, kind) do
      {:ok, nil} -> false
      {:ok, part} -> part in exchange_parts
      :error -> true
    end
  end

  defp source_holds?(_source, _exchange_parts), do: true

  # A body step of no direction (a Call's callee section) may run on
  # either body: both are named.
  defp own_body("request"), do: :request_body
  defp own_body("response"), do: :response_body
  defp own_body(_direction), do: [:request_body, :response_body]

  defp direction_parts("request"), do: @request_parts
  defp direction_parts("response"), do: @response_parts
  defp direction_parts(_direction), do: @request_parts ++ @response_parts
end
