defmodule ReactiveProxy.Pipelines.SecretParts do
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
  part of its direction and the variables.
  """

  alias ReactiveProxy.Pipelines.TenantVars
  alias ReactiveProxy.Plugins.Script

  @request_parts [:url, :request_headers, :request_body]
  @response_parts [:response_headers, :response_body]

  @location_parts %{
    "query" => :url,
    "request_headers" => :request_headers,
    "request_body" => :request_body,
    "response_headers" => :response_headers,
    "response_body" => :response_body,
    "vars" => :variables
  }

  @typedoc "A step's parts: see the moduledoc."
  @type t :: %{secret: [atom()], writes: [atom()]}

  # The plugins this module has a rule for. A plugin missing here writes
  # every part (fail-safe), and `SecretPartsTest` fails until someone
  # decides its parts.
  @known ~w(rewrite transform script map validate request respond fail configuration authorize call return continue upstream store)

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
  def of(id, settings, direction, refs) do
    writes = writes(id, settings, direction)
    %{secret: secret(id, settings, direction, refs, writes), writes: writes}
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
  The parts a Request step's call carries stamped references in: its URL
  when `url` (the step's URL template) names a secret, its headers when
  one of `header_values` does, and its whole request when the calling
  exchange already holds one (`exchange_parts`): the call's URL, headers
  and body are built from that exchange.
  """
  @spec of_call(String.t() | nil, [String.t()], [atom()]) :: [atom()]
  def of_call(url, header_values, exchange_parts) do
    own =
      if(secret_ref?(url), do: [:url], else: []) ++
        if Enum.any?(header_values, &secret_ref?/1), do: [:request_headers], else: []

    inherited = if exchange_parts == [], do: [], else: @request_parts
    Enum.uniq(exchange_parts ++ own ++ inherited)
  end

  # ── secret ─────────────────────────────────────────────────────────────

  # A Store step refuses a secret reference in its templates: a store
  # outlives the exchange whose token a stamp is tied to (`Plugins.Store`).
  defp secret(id, _settings, _direction, _refs, _writes)
       when id in ["respond", "fail", "request", "return", "continue", "upstream", "store"],
       do: []

  # Authorize takes no template: the token it writes is the value itself,
  # kept out of the recording by the `redact_headers` directive it returns
  # (`Plugins.Authorize`), never a stamped reference.
  defp secret("authorize", _settings, _direction, _refs, _writes), do: []

  # The callee's result may hold what its steps stamped: every part the
  # Call writes it to.
  defp secret("call", _settings, _direction, _refs, writes), do: writes

  defp secret("rewrite", _settings, "response", _refs, _writes), do: []

  defp secret("rewrite", settings, _direction, _refs, _writes) do
    for %{} = rewrite <- List.wrap(Map.get(settings, "rewrites")),
        Enum.any?(rewrite_values(rewrite), &secret_ref?/1),
        uniq: true,
        do: rewrite_part(Map.get(rewrite, "type"))
  end

  defp secret("script", settings, _direction, _refs, writes) do
    case Map.get(settings, "source") do
      source when is_binary(source) ->
        names = Script.literal_names(source)
        if names.secret != [] or names.dynamic, do: writes, else: []

      _none ->
        []
    end
  end

  # A plugin this module has no rule for may reach a secret without a
  # template (a plugin that says `tenant_vars?/1` gets the exchange's token
  # whatever its settings hold): every part it writes.
  defp secret(id, _settings, _direction, _refs, writes) when id not in @known, do: writes

  defp secret(_id, _settings, _direction, :unknown, writes), do: writes
  defp secret(_id, _settings, _direction, %{secret: []}, _writes), do: []
  defp secret(_id, _settings, _direction, _refs, writes), do: writes

  # ── writes ─────────────────────────────────────────────────────────────

  defp writes(id, _settings, _direction)
       when id in ["respond", "fail", "configuration", "return", "continue", "upstream"],
       do: []

  # Its To rows (`Plugins.Call`).
  defp writes("call", settings, _direction), do: Enum.uniq(row_parts(settings))

  # The request's Authorization header (`Plugins.Authorize`).
  defp writes("authorize", _settings, _direction), do: [:request_headers]

  defp writes("rewrite", _settings, "response"), do: [:response_headers]

  defp writes("rewrite", settings, _direction) do
    for %{} = rewrite <- List.wrap(Map.get(settings, "rewrites")),
        uniq: true,
        do: rewrite_part(Map.get(rewrite, "type"))
  end

  defp writes(id, settings, direction) when id in ["transform", "script", "map"] do
    own =
      case Map.get(settings, "target") do
        %{"in" => kind} -> List.wrap(Map.get(@location_parts, kind))
        _none -> [own_body(direction)]
      end

    Enum.uniq(List.flatten(own) ++ row_parts(settings) ++ [:variables])
  end

  defp writes(id, settings, _direction) when id in ["validate", "request", "store"],
    do: Enum.uniq(row_parts(settings) ++ [:variables])

  defp writes(_id, _settings, direction), do: direction_parts(direction) ++ [:variables]

  # ── helpers ────────────────────────────────────────────────────────────

  defp row_parts(settings) do
    for %{"to" => %{"in" => kind}} <- List.wrap(Map.get(settings, "targets")),
        part = Map.get(@location_parts, kind),
        part != nil,
        do: part
  end

  defp rewrite_values(rewrite) do
    for key <- ~w(add set modify),
        %{} = values <- [Map.get(rewrite, key)],
        {_name, value} <- values,
        do: value
  end

  # Every request rewrite but a header one changes the URL: `path`,
  # `rewrite`, `query`, `rewrite_host`, `rewrite_url` and `protocol`
  # (`Plugins.Transform.Head`). A new kind of rewrite is counted as the URL
  # until it gets a part of its own here.
  defp rewrite_part("headers"), do: :request_headers
  defp rewrite_part(_url_or_query), do: :url

  defp secret_ref?(text) when is_binary(text),
    do: String.contains?(text, "{{secret.") and TenantVars.refs(text).secret != []

  defp secret_ref?(_text), do: false

  # A body step of no direction (a Call's callee section) may run on
  # either body: both are named.
  defp own_body("request"), do: :request_body
  defp own_body("response"), do: :response_body
  defp own_body(_direction), do: [:request_body, :response_body]

  defp direction_parts("request"), do: @request_parts
  defp direction_parts("response"), do: @response_parts
  defp direction_parts(_direction), do: @request_parts ++ @response_parts
end
