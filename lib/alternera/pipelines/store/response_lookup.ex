defmodule Alternera.Pipelines.Store.ResponseLookup do
  @moduledoc """
  The proxy's response cache, the part a cache around Upstream (a pivot's
  `cache`, `Pipelines.Runner`) and a Response cache step
  (`Plugin.Provisional.ResponseCache`, answered by `Plugins.PluginHost`)
  share: whether a request is looked up at all, its key, the lookup with
  its single flight (`Store.Flight`), the answer a hit gives, and the
  response rules a fill is kept by. The runner records what it decided for
  a cache around Upstream; a step records it in its own outcome. The copy
  of the body a fill keeps is `Store.ResponseFill`'s.

  `decide/3` takes the cache as a step's `init/1` or the runner builds it
  (`t:Plugin.Provisional.ResponseCache.config/0`) and `facts`, what the
  exchange says around the request:

    * `tenant`, the pipeline's tenant, and `store_tenant`, the tenant whose
      store is read (a pipeline test's private store, else `tenant`);
    * `ref`, the store the entries live in (`ref/2`);
    * `vars` and `steps`, what the key reads besides the request;
    * `environment`, the tenant variables' environment
      (`TenantVars.environment/1`);
    * `dry_run?`, a lookup that may not write (a preview without a store of
      its own): it reads with `Store.peek/3` and counts no hit, miss or
      bypass; and `ignore_cache?`, a preview that reads no entry.

  It answers `{decision, info}`. `decision` is `{:hit, entry}` (the entry's
  file body pinned for this hit, `ResponseFill.pin/2`), `{:response_fill,
  fill}` (this exchange leads the flight, or refills after
  `skip_lookup_when`; `fill.reason` says which) or `{:bypass, reason}`.
  `info` holds the key as resolved (`key`), the store it was looked up in,
  `missed` for a lookup that found nothing, whatever the miss then did,
  `skipped_write` for one that may not write, and `ignored` for a preview
  that read no entry.
  """

  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.Store.Flight
  alias Alternera.Pipelines.Store.Limits, as: StoreLimits
  alias Alternera.Pipelines.Store.ResponseFill
  alias Alternera.Pipelines.TenantVars

  # How long a leader may hold a flight beyond its waiters' wait: six of
  # the runner's default deadlines. Read at run time, so this module takes
  # no compile-time dependency on the runner.
  defp lead_ms, do: Runner.default_deadline_ms() * 6

  @typedoc "What `decide/3` decided."
  @type decision :: {:hit, map()} | {:response_fill, map()} | {:bypass, String.t()}

  @doc """
  The store a cache's entries live in: a named store, or the cache's own
  under its pipeline, the pipeline's cache version and its id. Nil without
  a pipeline id: such a cache bypasses (`unavailable`).
  """
  @spec ref(map(), String.t() | nil) :: {:named, String.t()} | tuple() | nil
  def ref(%{store: store}, _pipeline_id) when is_binary(store) and store != "",
    do: {:named, store}

  def ref(cache, pipeline_id) when is_binary(pipeline_id),
    do: {:private, pipeline_id, cache.version, cache.id}

  def ref(_cache, _pipeline_id), do: nil

  @doc "Looks `request` up in `cache` (see the module doc)."
  @spec decide(map(), map(), map()) :: {decision(), map()}
  def decide(cache, request, facts) do
    method = request |> Map.get(:method, "GET") |> to_string() |> String.upcase()
    headers = Map.get(request, :headers) || %{}

    cond do
      is_nil(facts.tenant) or is_nil(facts.ref) ->
        {{:bypass, "unavailable"}, %{}}

      method not in ["GET", "HEAD"] ->
        {{:bypass, "method"}, %{}}

      not cache.response.cache_authorized and authorized?(request, headers) ->
        {{:bypass, "authorization"}, %{}}

      true ->
        case key(cache, request, facts) do
          :unresolved ->
            Store.count_bypass(facts.store_tenant, facts.ref)
            {{:bypass, "key_unresolved"}, %{}}

          {:ok, key} ->
            look_up_key(cache, request, facts, %{
              tenant: facts.store_tenant,
              ref: facts.ref,
              key: key,
              entry_key: CacheKey.entry_key(facts.ref, cache.id, key)
            })
        end
    end
  end

  # An authorized request: one with an `Authorization` header, or one a
  # reverse site signed in (`Proxy.ReverseSignIn`). The door removes the
  # credential it signed in with (an API key always, a token unless the
  # site passes it on) and a certificate or address sign-in has none, so
  # the header alone would miss exactly the requests whose answer may be
  # the client's own. So would it miss a client ID and secret the site
  # passes on for the upstream to check (`credential_passed_on`).
  defp authorized?(request, headers) do
    auth_info = Map.get(request, :auth_info)

    match?(%{signed_in_at_site: true}, auth_info) or
      match?(%{credential_passed_on: true}, auth_info) or
      HeaderUtils.get_header_case_insensitive(headers, "authorization") != nil
  end

  # The key, with the request's `Accept-Encoding` after it (A4): a body
  # kept compressed never reaches a client that did not ask for it. A
  # line break, which no header value holds, keeps the two apart; a Store
  # step's invalidate removes every variant by the part before it
  # (`Plugins.Store`).
  defp key(cache, request, facts) do
    data = %{
      request: Map.drop(request, [:pipeline_vars, :pipeline_state, :pipeline_result]),
      vars: facts.vars,
      steps: facts.steps,
      input: nil,
      path_params: Map.get(request, :path_params) || %{},
      body: nil,
      tenant_vars:
        if(CacheKey.tenant_vars?(cache.key_template),
          do: TenantVars.scope(facts.tenant, Map.get(facts, :environment))
        )
    }

    encodings = accept_encoding(Map.get(request, :headers) || %{})
    CacheKey.resolve(cache.key_template, data, %{"accept_encoding" => encodings})
  end

  @doc """
  A response cache's key template, parsed once (`CacheKey.compile/1`):
  `key` followed by a line break and `${accept_encoding}`, which `decide/3`
  fills with the codings the request accepts (`key/3`).
  """
  @spec key_template(String.t()) :: CacheKey.t()
  def key_template(key) when is_binary(key), do: CacheKey.compile(key <> "\n${accept_encoding}")

  # Not text (one that skipped the save check): a template that never resolves.
  def key_template(key), do: CacheKey.compile(key)

  # The codings a client accepts, in a stable form: lower case, each with
  # its parameters, sorted.
  defp accept_encoding(headers) do
    case HeaderUtils.get_header_case_insensitive(headers, "accept-encoding") do
      nil ->
        ""

      value ->
        value
        |> String.downcase()
        |> String.split(",")
        |> Enum.map(&String.replace(&1, ~r/\s+/, ""))
        |> Enum.reject(&(&1 == ""))
        |> Enum.sort()
        |> Enum.join(",")
    end
  end

  # A HEAD may be answered from an entry, never fill one: its response has
  # no body, and under a key without `${method}` a GET would get that
  # empty body (FR-033).
  defp look_up_key(cache, request, facts, target) do
    # A dry run looks up only; a HEAD is answered from an entry but never
    # fills one (`:dry_run` and `:head` stand for what a miss may not do).
    limit =
      cond do
        facts.dry_run? -> :dry_run
        request |> Map.get(:method, "GET") |> to_string() |> String.upcase() == "HEAD" -> :head
        true -> nil
      end

    cond do
      skip_lookup?(cache, request, facts.vars) ->
        # A dry run counts nothing: looking changes no counter.
        if limit != :dry_run, do: Store.count_bypass(target.tenant, target.ref)
        no_lookup(limit, cache, target)

      # A preview that ignores cached entries reads none: every lookup
      # misses, and the miss writes nothing (a preview is a dry run).
      Map.get(facts, :ignore_cache?) == true ->
        miss(limit, cache, request, Map.put(target, :ignored, true))

      true ->
        look_up_entry(limit, cache, request, target)
    end
  end

  defp look_up_entry(limit, cache, request, target) do
    with {:ok, %{kind: :response} = entry} <- read_entry(limit, target),
         {:ok, entry} <- ResponseFill.pin(entry, target.tenant) do
      {{:hit, entry}, target}
    else
      _miss_or_gone -> miss(limit, cache, request, target)
    end
  end

  # A dry run (a preview, the flow's hover on a recorded execution) reads
  # the entry as a viewer does (`Store.peek/3`): no hit or miss is counted
  # and the entry is not marked read, so it changes neither the store's
  # counters nor what eviction picks.
  defp read_entry(:dry_run, target), do: Store.peek(target.tenant, target.ref, target.entry_key)
  defp read_entry(_limit, target), do: Store.lookup(target.tenant, target.ref, target.entry_key)

  defp skip_lookup?(%{skip_lookup_when: []}, _request, _vars), do: false

  defp skip_lookup?(cache, request, vars) do
    subject = %{request: request, response: nil, vars: vars, steps: %{}, input: nil, error: nil}
    Matcher.node_matches?(cache.skip_lookup_when, subject)
  end

  # `skip_lookup_when` held: the response is fetched again and kept.
  defp no_lookup(:dry_run, _cache, target),
    do: {{:bypass, "dry_run"}, Map.put(target, :skipped_write, "dry_run")}

  defp no_lookup(:head, _cache, target), do: {{:bypass, "head"}, target}

  defp no_lookup(nil, cache, target),
    do: {{:response_fill, fill(cache, target, nil, "skip_lookup")}, target}

  # `missed` marks a lookup that found nothing (a Response cache step with
  # `on_miss: fail` fails then), whatever the miss then does.
  defp miss(:dry_run, _cache, _request, target),
    do:
      {{:bypass, "dry_run"},
       target |> Map.put(:skipped_write, "dry_run") |> Map.put(:missed, true)}

  defp miss(:head, _cache, _request, target) do
    Store.count_bypass(target.tenant, target.ref)
    {{:bypass, "head"}, Map.put(target, :missed, true)}
  end

  # A miss that fails leads no flight: no exchange behind it fills.
  defp miss(nil, %{on_miss: "fail"}, _request, target),
    do: {{:bypass, "miss"}, Map.put(target, :missed, true)}

  defp miss(nil, cache, request, target),
    do: join_flight(cache, request, Map.put(target, :missed, true))

  defp join_flight(cache, request, target) do
    flight_key = {target.tenant, target.ref, target.entry_key}
    leader = {request_owner(request), Map.get(request, :id) || make_ref()}
    wait_ms = cache.wait_ms || Store.settings(target.tenant).cache_wait_ms
    wait_ms = Flight.wait_ms(wait_ms, nil)

    case Flight.join(flight_key, leader, wait_ms, lead_ms: max(wait_ms, lead_ms())) do
      :lead ->
        {{:response_fill, fill(cache, target, {flight_key, leader}, nil)}, target}

      {:hit, entry} ->
        case ResponseFill.pin(entry, target.tenant) do
          {:ok, entry} ->
            {{:hit, entry}, target}

          :gone ->
            Store.count_bypass(target.tenant, target.ref)
            {{:bypass, "aborted"}, target}
        end

      :go ->
        Store.count_bypass(target.tenant, target.ref)
        {{:bypass, "aborted"}, target}

      :wait_timeout ->
        Store.count_bypass(target.tenant, target.ref)
        {{:bypass, "wait_timeout"}, target}
    end
  end

  defp request_owner(%{pipeline_owner: pid}) when is_pid(pid), do: pid
  defp request_owner(_request), do: self()

  defp fill(cache, target, flight, reason),
    do: %{
      tenant: target.tenant,
      ref: target.ref,
      key: target.key,
      entry_key: target.entry_key,
      flight: flight,
      reason: reason,
      ttl: cache.ttl,
      limits: cache.limits,
      cache_id: cache.id,
      active?: false
    }

  @doc """
  What an outcome says of a lookup: `status` (`hit`, `miss` or `bypass`),
  the key as shown (`shown_key/1`), a hit's `age_s`, the bypass's
  `reason`, and `skipped_write`.
  """
  @spec info(decision(), map()) :: map()
  def info(decision, info) do
    {status, reason, age} =
      case decision do
        {:hit, entry} ->
          {"hit", nil, Map.get(entry, :age_s, 0)}

        {:response_fill, %{reason: reason}} ->
          {if(reason, do: "bypass", else: "miss"), reason, nil}

        {:bypass, reason} ->
          {"bypass", reason, nil}
      end

    %{status: status, key: shown_key(Map.put_new(info, :key, nil)), age_s: age, reason: reason}
    |> Map.merge(Map.take(info, [:skipped_write]))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  What a Response cache step's outcome says of its lookup: `info/2`, but a
  miss that may not fill (a preview, a HEAD, `on_miss: fail`) is a miss all
  the same, with why it writes nothing, and `ignored` for a preview that
  ignores cached entries.
  """
  @spec step_info(decision(), map()) :: map()
  def step_info(decision, info) do
    shown = info(decision, info)

    shown =
      if is_map_key(info, :missed) and shown.status == "bypass" do
        shown
        |> Map.put(:status, "miss")
        |> Map.put(:skipped_write, Map.get(shown, :skipped_write) || shown[:reason])
        |> Map.delete(:reason)
      else
        shown
      end

    if is_map_key(info, :ignored), do: Map.put(shown, :ignored, true), else: shown
  end

  @doc """
  A key as an outcome shows it: a named store marked secret shows
  `[secret]` (`Store.Limits.secret?/2`).
  """
  @spec shown_key(map()) :: String.t() | nil
  def shown_key(%{key: nil}), do: nil

  def shown_key(%{tenant: tenant, ref: {:named, _name} = ref, key: key}),
    do: if(StoreLimits.secret?(tenant, ref), do: "[secret]", else: key)

  def shown_key(%{key: key}), do: key

  @doc """
  A stored response as an answer: its status, its headers as they came
  (their case kept), its body (a binary, or the file `ResponseFill.pin/2`
  linked for this hit, which the door streams and releases) and its
  trailers, with `Age` (FR-032) and, when the cache asks,
  `X-Cache-Status`.
  """
  @spec hit_answer(map(), map()) :: map()
  def hit_answer(%{value: value} = entry, cache) do
    headers = Enum.map(Map.get(value, "headers", []), fn [name, header] -> {name, header} end)
    age = [{"Age", Integer.to_string(Map.get(entry, :age_s, 0))}]
    # Lower case, as the miss and bypass go out: a header a pipeline adds
    # to the upstream's head goes out under its lower-case name
    # (`Streaming.ResponsePipelineTransforms`).
    status_header = if cache.response.status_header, do: [{"x-cache-status", "hit"}], else: []

    %{
      status: Map.fetch!(value, "status"),
      headers: drop_headers(headers, ["age", "x-cache-status"]) ++ age ++ status_header,
      body: Map.get(value, "body", <<>>),
      trailers:
        Enum.map(Map.get(value, "trailers", []), fn [name, trailer] -> {name, trailer} end),
      content_type: nil
    }
  end

  defp drop_headers(headers, names),
    do: Enum.reject(headers, fn {name, _value} -> String.downcase(to_string(name)) in names end)

  @doc """
  Why a response is not kept, or nil when it is: the response rules
  (FR-030, A3: 206, a status the cache does not keep, an event stream,
  `Set-Cookie` unless allowed) and `store_when`, read against `exchange`
  (`request` and `vars`).
  """
  @spec refusal(map(), map(), %{request: map(), vars: map()}) :: String.t() | nil
  def refusal(cache, response, exchange) do
    headers = Map.get(response, :headers) || %{}

    rule_refusal(cache, Map.get(response, :status), headers) ||
      store_when_refusal(cache, response, exchange)
  end

  defp store_when_refusal(%{store_when: nil}, _response, _exchange), do: nil

  defp store_when_refusal(cache, response, exchange) do
    subject = %{
      request: exchange.request,
      response: response,
      vars: exchange.vars,
      steps: %{},
      input: nil,
      error: nil
    }

    unless Matcher.node_matches?(cache.store_when, subject), do: "store_when_false"
  end

  defp rule_refusal(cache, status, headers) do
    type = HeaderUtils.get_header_case_insensitive(headers, "content-type") || ""

    cond do
      status == 206 ->
        "partial_content"

      status not in cache.response.statuses ->
        "status"

      String.starts_with?(String.downcase(type), "text/event-stream") ->
        "event_stream"

      not cache.response.allow_set_cookie and
          HeaderUtils.get_header_case_insensitive(headers, "set-cookie") != nil ->
        "set_cookie"

      true ->
        nil
    end
  end

  @doc """
  Ends a fill that is not kept: its flight is abandoned, so its waiters run
  uncached, and, with `count?`, the store counts a bypass.
  """
  @spec give_up(map(), boolean()) :: :ok
  def give_up(fill, count?) do
    with {flight_key, leader} <- fill.flight, do: Flight.abandon(flight_key, leader)
    if count?, do: Store.count_bypass(fill.tenant, fill.ref)
    :ok
  end
end
