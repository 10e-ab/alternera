defmodule AlterneraProxy.Pipelines.SavedStepOutputs do
  @moduledoc """
  The outputs a pipeline keeps of its played steps (`pipelines.step_outputs`):
  what a step that reaches outside (`AlterneraProxy.Plugin`'s `side_effect?/0`)
  wrote when it ran for real in the editor's preview, or when it ran on the
  linked exchange's live traffic ("Use the recorded call").

  One entry per step id, JSON-ready (string keys), as stored:

      %{
        "plugin" => "request",
        "fingerprint" => "hmac-sha256:…",     # the call that produced it
        "ran_at" => "2026-10-10T12:00:00.000000Z",
        "ran_by_user_id" => uuid | nil,
        "source" => "run" | "recorded",
        "preview_exchange_id" => uuid | nil,  # the exchange the preview ran on
        "exchange_id" => uuid | nil,          # the call's own recorded exchange
        "summary" => map,                     # the plugin's summary
        "writes" => [[location settings, value], …] | nil,
        "writes_kept" => boolean,
        "writes_partial" => boolean,           # some kept, not all
        "writes_bytes" => integer,
        "record" => map                       # the plugin's copy, redacted
      }

  The writes are what a later preview feeds into the step
  (`Pipelines.Runner`). Each is kept when its value is JSON and at most
  64 KB as JSON (`max_value_bytes/0`), the cap of the pipeline's copy of
  its linked exchange: a step whose To list writes a large body and a
  small status keeps the status (`"writes_partial" => true`). When one is
  not kept the entry says so (`"writes_kept" => false`) and the preview
  says what the steps after it miss.
  Nothing is kept that the tenant's recording would not store
  (`DataRedactor`): a write is redacted as an execution's variables and the
  exchange are (a variable or header by its name, the whole value; a query
  parameter by its name; a body or a value at a JSON path in it by the body
  patterns), so a later preview writes the redaction marker where the step
  wrote a redacted value, as the recording would show it. The record's
  headers, URL and bodies, text or base64, are redacted the same way, and
  so is the query of every URL in the plugin's summary (a Request step's
  `calls`). All of it is masked where shown.
  """

  require Logger

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.EndpointConfig
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Location

  @type entry :: %{String.t() => term()}

  @typedoc "What the runner hands back for a played step."
  @type played :: %{
          required(:plugin) => String.t(),
          required(:fingerprint) => String.t() | nil,
          required(:writes) => [{map(), term()}],
          required(:summary) => map(),
          required(:record) => map() | nil
        }

  @doc """
  A fingerprint of a resolved call from its parts, `"hmac-sha256:"` and
  hex: each part a string, nil, or a list of `{name, value}` pairs, written
  length-prefixed in order, so it depends only on the values and never on
  the runtime's term encoding (a saved output stays current across an OTP
  upgrade). The parts can hold secrets (a resolved header value), so it is
  an HMAC keyed from the endpoint's `secret_key_base`: a stored fingerprint
  cannot confirm a guessed secret without that key. Changing the key makes
  every saved output read as stale once.

  A part may also be a body handle (`Plugin.Body`, a Request step's
  source held in a file): it hashes as its bytes would, read from the file
  a chunk at a time, so a body in memory and the same body in a file have
  one fingerprint.
  """
  @spec fingerprint([String.t() | nil | [{String.t(), String.t()}] | Body.t()]) :: String.t()
  def fingerprint(parts) do
    mac =
      Enum.reduce(parts, :crypto.mac_init(:hmac, :sha256, fingerprint_key()), fn part, mac ->
        feed_part(mac, part)
      end)

    "hmac-sha256:" <> Base.encode16(:crypto.mac_final(mac), case: :lower)
  end

  defp feed_part(mac, {:inline, text}), do: feed_part(mac, text)

  defp feed_part(mac, {:file, _path, size} = body) do
    body
    |> Body.stream()
    |> Enum.reduce(:crypto.mac_update(mac, <<size::32>>), &:crypto.mac_update(&2, &1))
  end

  defp feed_part(mac, part), do: :crypto.mac_update(mac, fingerprint_part(part))

  defp fingerprint_key do
    secret =
      case EndpointConfig.env([])[:secret_key_base] do
        secret when is_binary(secret) and secret != "" ->
          secret

        _missing ->
          warn_missing_secret()
          ""
      end

    :crypto.hash(:sha256, "#{secret}:step-output-fingerprint")
  end

  # Logged once per node: without the secret the fingerprints are unkeyed.
  defp warn_missing_secret do
    unless :persistent_term.get({__MODULE__, :missing_secret_warned}, false) do
      :persistent_term.put({__MODULE__, :missing_secret_warned}, true)
      Logger.warning("Step output fingerprints are unkeyed: the endpoint has no secret_key_base")
    end
  end

  defp fingerprint_part(nil), do: <<0xFFFFFFFF::32>>
  defp fingerprint_part(text) when is_binary(text), do: [<<byte_size(text)::32>>, text]

  defp fingerprint_part(pairs) when is_list(pairs),
    do: [
      <<length(pairs)::32>>
      | Enum.map(pairs, fn {name, value} -> [fingerprint_part(name), fingerprint_part(value)] end)
    ]

  @doc "The most one saved value may take as JSON, in bytes."
  @spec max_value_bytes() :: pos_integer()
  def max_value_bytes, do: ExchangeSnapshot.max_body_size()

  @doc """
  The stored entry for `played`, the runner's result for a step that ran
  for real. `meta`: `:tenant_id` (for the redaction), `:source`
  (`"run"` or `"recorded"`), `:ran_by_user_id`, `:preview_exchange_id`,
  and `:fingerprint` to use instead of the played one (a recorded call is
  saved under the fingerprint the preview resolves now).
  """
  @spec entry(played(), map()) :: entry()
  def entry(played, meta) do
    # Kept as the settings write a secret reference, without the token of
    # the run that stamped it (`Pipelines.WireSecrets`).
    played = WireSecrets.unstamp_term(played)
    tenant_id = Map.get(meta, :tenant_id)
    marks = StepVars.header_marks(played.summary)

    {writes, kept?, bytes} =
      played.writes |> redact_writes(tenant_id, marks) |> stored_writes()

    summary = jsonable(played.summary)

    %{
      "plugin" => played.plugin,
      "fingerprint" => Map.get(meta, :fingerprint) || played.fingerprint,
      "ran_at" => DateTime.to_iso8601(Map.get(meta, :ran_at) || DateTime.utc_now()),
      "ran_by_user_id" => Map.get(meta, :ran_by_user_id),
      "source" => Map.get(meta, :source, "run"),
      "preview_exchange_id" => Map.get(meta, :preview_exchange_id),
      "exchange_id" => call_exchange_id(played),
      "summary" => summary |> Map.delete("fingerprint") |> redact_urls(tenant_id),
      "writes" => writes,
      "writes_kept" => kept?,
      "writes_partial" => not kept? and writes != nil,
      "writes_bytes" => bytes,
      "record" => redact_record(played.record, tenant_id)
    }
  end

  # The exchange the step's call was recorded under: the record's, else the
  # summary's last call.
  defp call_exchange_id(%{record: %{"response" => %{"exchange_id" => id}}}) when is_binary(id),
    do: id

  defp call_exchange_id(%{summary: summary}) do
    summary
    |> Map.get(:calls, Map.get(summary, "calls", []))
    |> List.wrap()
    |> List.last()
    |> case do
      %{} = call -> to_string_or_nil(Map.get(call, :exchange_id) || Map.get(call, "exchange_id"))
      _none -> nil
    end
  end

  # Each value is encoded once: its size decides whether it is kept, and
  # `writes_bytes` is the sum of all of them. Nil when none is kept.
  defp stored_writes(writes) do
    sized =
      Enum.map(writes, fn {location, value} = write ->
        case Jason.encode(value) do
          {:ok, json} ->
            {write, byte_size(json), byte_size(json) <= max_value_bytes()}

          {:error, error} ->
            Logger.info(
              "Step output write to #{Location.describe(location)} not kept: " <>
                "its value is not JSON (#{Exception.message(error)})"
            )

            {write, approx_bytes(value), false}
        end
      end)

    kept =
      for {{location, value}, _size, true} <- sized, do: [Location.to_settings(location), value]

    bytes = sized |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    {if(kept == [], do: nil, else: kept), length(kept) == length(writes), bytes}
  end

  # The plugin's summary may name URLs (a Request step's `calls`): each
  # `"url"` value anywhere in it has its query redacted as the record's URL.
  defp redact_urls(summary, tenant_id), do: DataRedactor.redact_url_queries(summary, tenant_id)

  # A write as the tenant's recording would store it (see the module doc).
  # A variable, context name or outer pipeline parameter a header row
  # wrote is redacted as that header too (`StepVars.header_marks/1`).
  defp redact_writes(writes, tenant_id, marks),
    do:
      Enum.map(writes, fn {location, value} ->
        {location, redact_write(location, value, tenant_id, marks)}
      end)

  defp redact_write(%{in: kind, name: name} = location, value, tenant_id, marks)
       when kind in [:vars, :context, :outer] and is_binary(name) do
    key = Location.mark_key(location)

    if Map.has_key?(marks, key),
      do: %{key => value} |> StepVars.redact_vars_map(tenant_id, marks) |> Map.fetch!(key),
      else: redact_write(location, value, tenant_id)
  end

  defp redact_write(location, value, tenant_id, _marks),
    do: redact_write(location, value, tenant_id)

  defp redact_write(%{in: kind, name: name}, value, tenant_id)
       when kind in [:vars, :context, :request_headers, :response_headers] and is_binary(name),
       do: %{name => value} |> DataRedactor.redact_headers(tenant_id) |> Map.fetch!(name)

  defp redact_write(%{in: kind, name: nil}, value, tenant_id)
       when kind in [:vars, :context, :request_headers, :response_headers] and is_map(value),
       do: DataRedactor.redact_headers(value, tenant_id)

  defp redact_write(%{in: :query, name: name}, value, tenant_id) when is_binary(name),
    do: %{name => value} |> DataRedactor.redact_query_params(tenant_id) |> Map.fetch!(name)

  defp redact_write(%{in: :query, name: nil}, value, tenant_id) when is_map(value),
    do: DataRedactor.redact_query_params(value, tenant_id)

  defp redact_write(%{in: kind}, value, tenant_id) when kind in [:request_body, :response_body],
    do: redact_body_value(value, tenant_id)

  # A header, variable or query location left over (a whole-map location
  # with a value that is not a map): no name to judge it by, so it is kept
  # as the marker whenever the tenant redacts at all.
  defp redact_write(%{in: kind}, value, tenant_id)
       when kind in [:vars, :context, :request_headers, :response_headers, :query] do
    if DataRedactor.redaction_enabled?(tenant_id), do: DataRedactor.redacted_value(), else: value
  end

  defp redact_write(_location, value, _tenant_id), do: value

  # A body, or a JSON value at a path in one: the body patterns apply to its
  # text, as to a recorded body. A JSON value is redacted as its JSON text
  # and read back; text the redaction left that no longer parses stays text.
  defp redact_body_value(value, tenant_id) when is_binary(value),
    do: DataRedactor.redact_body(value, tenant_id)

  defp redact_body_value(value, tenant_id) do
    case Jason.encode(value) do
      {:ok, json} ->
        redacted = DataRedactor.redact_body(json, tenant_id)

        if redacted == json do
          value
        else
          case Jason.decode(redacted) do
            {:ok, decoded} -> decoded
            {:error, _} -> redacted
          end
        end

      {:error, _} ->
        value
    end
  end

  # Only for a value that is not JSON (its writes are not kept): a rough
  # size for the "too large or not JSON" note, not the JSON size the cap
  # measures, and dependent on the runtime's term encoding.
  defp approx_bytes(value) when is_binary(value), do: byte_size(value)
  defp approx_bytes(value), do: value |> :erlang.term_to_binary() |> byte_size()

  @doc """
  The writes of a stored entry for the runner, `{:ok, [{location, value}]}`
  (all of them, or those kept when only some were), `{:not_kept, bytes}`
  when the entry kept none, or `:error` (logged) when a stored location no
  longer parses.
  """
  @spec writes(entry()) :: {:ok, [{map(), term()}]} | {:not_kept, integer()} | :error
  def writes(%{"writes" => writes}) when is_list(writes) do
    Enum.reduce_while(writes, {:ok, []}, fn
      [settings, value], {:ok, acc} ->
        case Location.parse(settings) do
          {:ok, location} ->
            {:cont, {:ok, [{location, value} | acc]}}

          {:error, reason} ->
            Logger.warning("Saved step output has an unusable location: #{reason}")
            {:halt, :error}
        end

      other, _acc ->
        Logger.warning("Saved step output has an unusable write: #{inspect(other, limit: 3)}")
        {:halt, :error}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      :error -> :error
    end
  end

  def writes(entry) when is_map(entry), do: {:not_kept, Map.get(entry, "writes_bytes") || 0}

  @doc """
  What the preview shows of a stored entry on the step's outcome
  (`:saved_output` in its summary), given the summary of the step's dry run
  now and the tenant whose redaction the kept copy went through: when and how it was made, the call's exchange and status, whether it
  is stale against the dry run's `:fingerprint`, whether the writes were
  kept, the record, and for a stale one what changed: `call_then` (the
  saved call's method and URL, from its record), `call_now` (the dry run's
  `:call`, when the plugin gives one) and `changed`, the parts that differ
  (`"method"`, `"URL"`), or `["headers, body or proxy user"]` when neither
  does.
  """
  @spec shown(entry(), map(), String.t() | nil) :: map()
  def shown(entry, summary, tenant_id \\ nil) when is_map(summary) do
    stale? = stale?(entry, Map.get(summary, :fingerprint))
    call_then = saved_call(entry)
    call_now = Map.get(summary, :call)

    %{
      ran_at: Map.get(entry, "ran_at"),
      source: Map.get(entry, "source"),
      exchange_id: Map.get(entry, "exchange_id"),
      status: get_in(entry, ["summary", "status"]),
      stale?: stale?,
      call_then: call_then,
      call_now: call_now,
      changed: if(stale?, do: changed(call_then, redact_call(call_now, tenant_id)), else: []),
      writes_kept?: Map.get(entry, "writes_kept") == true,
      writes_partial?: Map.get(entry, "writes_partial") == true,
      writes_bytes: Map.get(entry, "writes_bytes"),
      record: Map.get(entry, "record")
    }
  end

  defp saved_call(%{"record" => %{"request" => %{"method" => method, "url" => url}}}),
    do: %{method: method, url: url}

  defp saved_call(_entry), do: nil

  # The saved call's URL was redacted when it was kept (`entry/2`); the one
  # resolved now is redacted the same way before the two are compared, so a
  # redacted query value does not read as a changed URL.
  defp redact_call(%{url: url} = call, tenant_id),
    do: %{call | url: DataRedactor.redact_url_query(url, tenant_id)}

  defp redact_call(call, _tenant_id), do: call

  # The parts of the call that differ; neither method nor URL means the
  # headers, the body or the proxy user (the fingerprint's other parts).
  defp changed(%{method: m1, url: u1}, %{method: m2, url: u2}) do
    case for({true, part} <- [{m1 != m2, "method"}, {u1 != u2, "URL"}], do: part) do
      [] -> ["headers, body or proxy user"]
      parts -> parts
    end
  end

  defp changed(_then, _now), do: []

  @doc """
  Whether a saved entry was made by another call than `fingerprint` names.
  A dry run that could not resolve its call (nil) cannot tell: not stale.
  """
  @spec stale?(entry(), String.t() | nil) :: boolean()
  def stale?(_entry, nil), do: false
  def stale?(entry, fingerprint), do: Map.get(entry, "fingerprint") != fingerprint

  @doc """
  `outputs` without the entries whose step id is not in `step_ids`; nil and
  anything not a map count as none. The played upstream response
  (`Pipelines.PreviewUpstream.key/0`) belongs to no step and is kept.
  """
  @spec prune(map() | nil, [String.t()]) :: map()
  def prune(outputs, step_ids) when is_map(outputs),
    do: Map.take(outputs, [PreviewUpstream.key() | step_ids])

  def prune(_outputs, _step_ids), do: %{}

  # -- the record ------------------------------------------------------------

  @doc """
  A record (the plugin's copy of a call) redacted for `tenant_id`: header
  values by name, the URL's query and text bodies by the tenant's lists.
  Exported for the masking of a record that is shown.
  """
  @spec redact_record(map() | nil, String.t() | nil) :: map() | nil
  def redact_record(nil, _tenant_id), do: nil

  def redact_record(record, tenant_id) when is_map(record) do
    Map.new(record, fn
      {side, %{} = message} when side in ["request", "response"] ->
        {side, redact_message(message, tenant_id)}

      other ->
        other
    end)
  end

  # Only the keys a message has are redacted; none is added.
  defp redact_message(message, tenant_id) do
    message
    |> update_present("headers", &redact_headers(&1, tenant_id))
    |> update_present("url", &DataRedactor.redact_url_query(&1, tenant_id))
    |> update_present("body", fn
      %{"text" => text} = body when is_binary(text) ->
        %{body | "text" => DataRedactor.redact_body(text, tenant_id)}

      %{"base64" => data} = body when is_binary(data) ->
        %{body | "base64" => redact_base64(data, tenant_id)}

      body ->
        body
    end)
  end

  # A body that is not text is kept as base64; the tenant's body patterns
  # apply to its bytes as the recording applies them to a stored binary
  # body (`HttpExchangeRecorder`). Data that does not decode is dropped
  # rather than kept unredacted.
  defp redact_base64(data, tenant_id) do
    case Base.decode64(data) do
      {:ok, bytes} ->
        bytes |> DataRedactor.redact_body(tenant_id) |> Base.encode64()

      :error ->
        Logger.warning("Step output: a kept body is not valid base64; it is not kept")
        ""
    end
  end

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, fun.(value))
      :error -> map
    end
  end

  defp redact_headers(headers, tenant_id) when is_list(headers) do
    Enum.map(headers, fn
      [name, value] ->
        [name, %{name => value} |> DataRedactor.redact_headers(tenant_id) |> Map.fetch!(name)]

      other ->
        other
    end)
  end

  defp redact_headers(headers, _tenant_id), do: headers

  # -- JSON ------------------------------------------------------------------

  @doc "A summary or value as JSON-ready data: string keys, atoms as strings."
  @spec jsonable(term()) :: term()
  def jsonable(%DateTime{} = value), do: DateTime.to_iso8601(value)

  def jsonable(%_{} = struct),
    do: struct |> Map.from_struct() |> Map.drop([:__meta__, :__metadata__]) |> jsonable()

  def jsonable(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), jsonable(value)} end)

  def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  def jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()

  def jsonable(value) when is_atom(value) and not is_boolean(value) and not is_nil(value),
    do: Atom.to_string(value)

  def jsonable(value), do: value

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(value), do: to_string(value)
end
