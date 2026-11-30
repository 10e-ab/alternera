defmodule Alternera.Proxy.Streaming.BodyRewrite do
  @moduledoc """
  Rewrites a held request or response body by running the body phase of
  the applied pipelines' steps (`Pipelines.Runner.run_body/5`).

  The codec hands over the entity body: the bytes between the head and the
  end of the message with any chunked framing removed, still in its
  `Content-Encoding`. It is decoded, within the tenant's
  `body_inspect_max_bytes`, transformed, and encoded again with the same
  coding, so the receiver gets what it would have got from the sender, with
  the pipelines' change applied. The codec then frames it with a new
  `Content-Length`.

  A body is not held when its coding is one the proxy cannot decode (an
  unknown coding, or several), when it decodes to more than the cap or when
  it is not a complete encoded stream. What becomes of the steps is
  `unheld/5`'s: in a pipeline that refuses a body it cannot hold (its
  `over_limit`, `"refuse"` unless it says `"bypass"`) the first body step
  the walk reaches fails, `body_too_large` for a size and
  `body_unavailable` otherwise; in one that bypasses, the steps are
  skipped, the codec forwards the original bytes and the pipeline
  execution records the reason (`record_outcome/3`).

  A step of a refusing pipeline that leaves a body larger than the cap
  fails `body_too_large` as it runs (`Runner.run_body/6`'s `cap:`). When
  only a bypassing pipeline's steps made it larger, the original bytes are
  forwarded (`{:unchanged, outcomes}`) and each step that changed the body
  is recorded as skipped with the reason, so the execution still shows
  which steps ran. A body that cannot be encoded again, or a request body
  over the cap once its secret references resolve, fails the exchange
  closed when a refusing pipeline's step made the last change, and is
  forwarded as it came otherwise (`{:skip, reason}`).

  The cap is the exchange's hold (`hold_cap/3`): the tenant's
  `body_inspect_max_bytes`, or the largest `body_max_bytes` of the matched
  pipelines that take this side's body phase when one sets a larger
  limit. The reasons name which: "body over the cap" for the tenant's,
  "body over the limit" for a pipeline's.

  The cap applies to the body as it would be sent, with its secret
  references resolved, as well as to the body the steps left.

  A request body leaves the proxy from here, so the secret references the
  steps stamped into it are resolved in the copy that is encoded and sent
  (`Pipelines.WireSecrets`, with the token on the exchange's request). One
  that cannot be resolved fails the exchange closed, as a failed step does
  (`{:unchanged, outcomes, exchange}` with the exchange's stop set): the
  request is not sent, and the codec answers 502.
  """

  require Logger
  require Alternera.Plugin.Body

  alias Alternera.Compression
  alias Alternera.HeaderUtils
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HeldDiskBudget
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.LocalAnswer
  alias Alternera.Settings.Defaults

  @over_cap "rewritten body over the cap"
  @over_limit "rewritten body over the limit"

  @rewritable_codings ~w(identity gzip x-gzip deflate br zstd)

  # The first compression of a body happens on the request path, so brotli
  # is run at a CDN-style quality rather than the library's slow maximum
  # (the same reasoning as the mock serve-time re-compression).
  @brotli_quality 5

  # What a body compressed again is read a time (`encode_streamed/3`).
  @encode_read_bytes 65_536

  @type side :: :request | :response

  @typedoc """
  How much of one side's body the codec holds for the matched pipelines
  (`hold_cap/3`), what becomes of a larger body (`:refuse` fails the body
  phase, `:bypass` sends it on untouched) and whose limit it is.
  """
  @type hold :: %{
          required(:cap) => pos_integer(),
          required(:over_limit) => :refuse | :bypass,
          required(:source) => :tenant | {:pipeline, String.t() | nil},
          optional(:ceiling?) => boolean(),
          optional(:number) => map(),
          optional(:spool) => keyword()
        }

  @typedoc "Per pipeline given, the outcomes of its steps that took the body."
  @type step_outcomes :: [[PipelineHook.outcome()]]

  @type outcome ::
          {:applied, step_outcomes()}
          | {:unchanged, step_outcomes()}
          | {:streamed, step_outcomes()}
          | {:skipped, String.t()}

  @doc """
  The applied pipelines the body phase of this side runs over: `[]` when
  none has a step asking for this side's body (or, for the request, a step
  that reads the request body in a response phase,
  `Runner.keep_request_body?/1`), so the body need not be held; otherwise
  every applied pipeline up to the last one that asks, in cascade order.
  The ones before it that ask for nothing are there for their On error: a
  body-phase failure goes to the nearest earlier applied pipeline that has
  one (`Runner.handle_error/5`), as a head-phase failure does, so a
  pipeline that matches first with Continue can answer every later
  pipeline's errors.
  """
  @spec pipelines_for([map()], side()) :: [map()]
  def pipelines_for(pipelines, side) when is_list(pipelines) do
    case pipelines |> Enum.reverse() |> Enum.drop_while(&(not asks?(&1, side))) do
      [] -> []
      reversed -> Enum.reverse(reversed)
    end
  end

  def pipelines_for(_pipelines, _side), do: []

  defp asks?(pipeline, side) do
    PipelineHook.needs_phase?([pipeline], phase(side)) or
      (side == :request and PipelineHook.keep_request_body?([pipeline]))
  end

  @doc """
  The hold for one side of an exchange: the tenant's cap (`tenant_cap`,
  its `body_inspect_max_bytes`) unless a pipeline asking for that side's
  body (`pipelines_for/2`) sets a larger `body_max_bytes`, in which case
  the largest such limit.
  A pipeline's limit only raises the hold: one below the tenant's cap
  leaves the tenant's.

  The hold's `over_limit` says whether a pipeline's own limit refuses:
  `:refuse` when any pipeline that set a limit above the tenant's cap says
  `"refuse"` (the default), `:bypass` when all of them say `"bypass"`, and
  `:bypass` for the tenant's own cap. It decides only what a pipeline's
  limit costs before the body is read: a body whose steps could stream is
  held instead, so it is measured (`stream_or_hold/6`), and a declared
  length over it is refused at the head. Whether a body the codec does not
  hold fails a pipeline's steps is each pipeline's own `over_limit`
  (`unheld/5`), over the tenant's cap too.

  No hold is larger than the instance's ceiling on a held body
  (`HeldDiskBudget.body_max_bytes/0`): a `body_max_bytes` of 0, or one at
  or above it, holds up to it, and the hold says `ceiling?: true` and
  `:refuse`, whatever the pipelines say. A body over it is refused by the
  codec (`refused/5`), and what was spooled of it is dropped, never sent
  on; streaming steps still stream under it (`stream_or_hold/6`).

  The hold so worked out is the exchange's number. It rises to the ceiling
  (`ceiling?: true`, `:refuse`) when a pipeline asking for the body takes
  it only as handles (`Runner.handles_only?/2`, a Request step): such a
  pipeline never loads the body, so no number bounds what it can take.
  It rises the same way, and says `warn?: true`, when a pipeline asking
  for it says `over_limit: "warn"`: that pipeline's steps run on a body
  over the number, with a notice (`Pipelines.OverLimitNotices`), so the
  codec must hold it whole; it is never streamed (`stream_or_hold/6`). The
  raised hold carries the number as `number`, and the steps of every other
  pipeline take a body over it as one not held (`rewrite/7`, the runner's
  `run_body/6` `number:`); a body a step changes is bounded by the number
  too, never by the raised hold.
  """
  @spec hold_cap([map()] | term(), side(), pos_integer()) :: hold()
  def hold_cap(pipelines, side, tenant_cap) when is_list(pipelines) do
    ceiling = HeldDiskBudget.body_max_bytes()
    number = pipelines |> raised_hold(side, tenant_cap) |> within_ceiling(ceiling)

    cond do
      Map.get(number, :ceiling?) == true ->
        number

      warns?(pipelines, side) ->
        number |> raised(ceiling) |> Map.put(:warn?, true)

      handles_only?(pipelines, side) ->
        raised(number, ceiling)

      true ->
        number
    end
  end

  def hold_cap(_pipelines, _side, tenant_cap),
    do: tenant_cap |> tenant_hold() |> within_ceiling(HeldDiskBudget.body_max_bytes())

  defp raised(number, ceiling),
    do: %{
      cap: ceiling,
      over_limit: :refuse,
      ceiling?: true,
      source: number.source,
      number: number
    }

  defp within_ceiling(%{cap: cap} = hold, ceiling) when cap == :infinity or cap >= ceiling,
    do: %{hold | cap: ceiling, over_limit: :refuse} |> Map.put(:ceiling?, true)

  defp within_ceiling(hold, _ceiling), do: hold

  defp raised_hold(pipelines, side, tenant_cap) do
    raising =
      pipelines
      |> Enum.filter(&asks?(&1, side))
      |> Enum.flat_map(fn pipeline ->
        case field(pipeline, :body_max_bytes) do
          # 0 is up to the ceiling (`within_ceiling/2`): above every other
          # limit, as the atom is in term order.
          0 -> [{:infinity, pipeline}]
          limit when is_integer(limit) and limit > tenant_cap -> [{limit, pipeline}]
          _ -> []
        end
      end)

    case raising do
      [] ->
        tenant_hold(tenant_cap)

      _ ->
        {limit, pipeline} = Enum.max_by(raising, &elem(&1, 0))

        over_limit =
          if Enum.any?(raising, fn {_, p} -> field(p, :over_limit) != "bypass" end),
            do: :refuse,
            else: :bypass

        %{cap: limit, over_limit: over_limit, source: {:pipeline, field(pipeline, :name)}}
    end
  end

  defp tenant_hold(tenant_cap), do: %{cap: tenant_cap, over_limit: :bypass, source: :tenant}

  # A pipeline asking for the body that runs its steps on one over the
  # number (`over_limit` "warn"): the hold rises to the ceiling for it.
  defp warns?(pipelines, side),
    do: Enum.any?(pipelines, &(asks?(&1, side) and PipelineHook.warns_over_limit?(&1)))

  defp handles_only?(pipelines, side) do
    phase = phase(side)
    Enum.any?(pipelines, &(asks?(&1, side) and PipelineHook.handles_only?(&1, phase)))
  end

  # What bounds a body the steps leave: the exchange's number, never a hold
  # raised past it (`hold_cap/3`).
  defp written_cap(%{number: number}), do: cap_bytes(number)
  defp written_cap(hold), do: cap_bytes(hold)

  @doc """
  The options `Runner.run_body/6` runs a body held under `hold` with, as
  the codecs run it (`rewrite/7`): `cap:`, the exchange's number that
  bounds what the steps leave, for a hold raised past it the `number:`
  refusal every pipeline but an all-handle one meets, and for a hold that
  spools (`hold.spool`) the `spool:` options the runner writes a body a
  step left in memory out with. A preview and a pipeline test run use
  them, so they run the steps as traffic does; their holds do not spool.
  """
  @spec run_opts(hold(), :request | :response) :: keyword()
  def run_opts(hold, side),
    do: [cap: finite_cap(written_cap(hold))] ++ number_opts(hold, side) ++ spool_opts(hold)

  # The hold's spool options, for a step that writes a body of its own to
  # a file (`Pipelines.Runner`'s `body_spool`, `Plugin.Host.open_body_spool/2`).
  defp spool_opts(%{spool: opts}) when is_list(opts), do: [spool: opts]
  defp spool_opts(_hold), do: []

  # The runner's `number:` for a hold raised past the exchange's number:
  # the refusal a body over it is, for every pipeline but an all-handle one.
  defp number_opts(%{number: number}, side) do
    unheld = Unheld.over_hold(number, side)

    [
      number: %{
        bytes: cap_bytes(number),
        reason: unheld.reason,
        type: Unheld.error_type(unheld),
        message: unheld.message,
        status: Unheld.status(unheld, side)
      }
    ]
  end

  defp number_opts(_hold, _side), do: []

  # A prepared pipeline carries atom keys (the interpreter's struct map,
  # the compiler's prepared map); a compiled payload may carry strings.
  defp field(pipeline, key) do
    case Map.fetch(pipeline, key) do
      {:ok, value} -> value
      :error -> Map.get(pipeline, Atom.to_string(key))
    end
  end

  @doc """
  Claims the bytes a hold may take from the instance's held-bytes budget
  (`Proxy.HeldBytesBudget`): the message's `Content-Length` when it is
  known and within the cap, the cap otherwise. `{:error, :budget_exhausted}`
  means the codec does not hold the body: it goes through untouched and the
  pipelines record `budget_reason/0`. A hold that spools (`hold.spool`)
  keeps at most its spool threshold in memory, so it claims no more than
  that, and with no length known only a first step
  (`BodySpool.first_memory_step/1`): the hold returned carries the claim
  in its spool options (`:memory_claim`), and the spool grows it as the
  body comes, spilling to its file when the budget refuses a step. The
  claim is released with `HeldBytesBudget.release/1` when the codec drops
  the buffer. The budget logs a refusal itself, once a second, and emits
  one telemetry event per refusal; the execution's reason is the
  per-exchange record.

  `wait: true` waits for room in the budget's line up to `HeldBytesBudget.claim_wait_ms/0`
  (`HeldBytesBudget.claim_waiting/3`): an HTTP/1.1 connection's codec,
  whose process carries one exchange at a time, so waiting stalls no
  other. Without it, a codec that carries other streams (HTTP/2) is
  refused at once. `gone?:` (`Streaming.PeerClosed.check/2`) ends the wait
  early when the client hangs up; the body is then not held, as when the
  wait runs out.
  """
  @spec claim_hold(hold(), non_neg_integer() | nil, keyword()) ::
          {:ok, HeldBytesBudget.claim(), hold()} | {:error, :budget_exhausted}
  def claim_hold(hold, content_length, opts \\ []) do
    known? = is_integer(content_length) and content_length >= 0
    cap = cap_bytes(hold)
    bytes = if known?, do: min(content_length, cap), else: cap
    bytes = min(bytes, in_memory_bytes(hold, known?))

    claimed =
      if Keyword.get(opts, :wait, false),
        do:
          HeldBytesBudget.claim_waiting(bytes, HeldBytesBudget.claim_wait_ms(),
            gone?: Keyword.get(opts, :gone?)
          ),
        else: HeldBytesBudget.claim(bytes)

    case claimed do
      {:ok, claim} -> {:ok, claim, with_memory_claim(hold, claim, bytes)}
      # Larger than the whole budget, a full line or a client that hung up
      # while it waited: not held, as a claim the budget had no room for.
      {:error, _not_taken} -> {:error, :budget_exhausted}
    end
  end

  # An unlimited cap with no spool is bounded by `cap_bytes/1` already.
  defp in_memory_bytes(%{spool: opts}, true) when is_list(opts),
    do: Keyword.fetch!(opts, :threshold)

  defp in_memory_bytes(%{spool: opts}, false) when is_list(opts),
    do: opts |> Keyword.fetch!(:threshold) |> BodySpool.first_memory_step()

  defp in_memory_bytes(hold, _known?), do: cap_bytes(hold)

  defp with_memory_claim(%{spool: opts} = hold, claim, bytes) when is_list(opts),
    do: %{hold | spool: Keyword.put(opts, :memory_claim, {claim, bytes})}

  defp with_memory_claim(hold, _claim, _bytes), do: hold

  @doc """
  The `Content-Length` a header list declares, or nil when it declares none
  or one that is not a single non-negative integer.
  """
  @spec declared_length([{String.t(), String.t()}]) :: non_neg_integer() | nil
  def declared_length(headers) when is_list(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if HeaderUtils.lower?(to_string(name), "content-length") do
        case Integer.parse(HeaderUtils.trim(to_string(value))) do
          {n, ""} when n >= 0 -> n
          _ -> false
        end
      end
    end) || nil
  end

  def declared_length(_headers), do: nil

  @doc "Why a body was not held when the held-bytes budget refused the claim."
  @spec budget_reason() :: String.t()
  def budget_reason, do: "held-bytes budget"

  @doc """
  The byte cap of a hold, or the cap itself when given as a number. A hold
  at the ceiling (`hold_cap/3`'s `ceiling?`, a pipeline's `body_max_bytes`
  of 0) holds up to it when it spools (`hold.spool`); one that cannot spool
  keeps its body in memory and is bounded by
  `Defaults.in_memory_hold_max_bytes/0`.
  """
  @spec cap_bytes(hold() | pos_integer()) :: pos_integer()
  def cap_bytes(%{ceiling?: true, spool: opts, cap: cap}) when is_list(opts), do: cap
  def cap_bytes(%{ceiling?: true, cap: cap}), do: min(cap, Defaults.in_memory_hold_max_bytes())
  def cap_bytes(%{cap: cap}), do: cap
  def cap_bytes(cap) when is_integer(cap), do: cap

  @doc """
  Whether `body` (a binary or a `Plugin.Body` handle) is past the
  exchange's number a raised hold carries (`hold_cap/3`'s `number`): a
  spy evaluates at most that, never the raised hold, and takes its
  truncated path above it, as it does for a body the codec did not hold.
  False for a hold that carries no number.
  """
  @spec past_number?(hold() | nil, term()) :: boolean()
  def past_number?(%{number: %{cap: _} = number}, body) when not is_nil(body),
    do: Body.size(Body.wrap(body)) > cap_bytes(number)

  def past_number?(_hold, _body), do: false

  @doc """
  Rewrites `entity`, encoded with `content_encoding` (a header value, or
  nil), within `cap` decoded bytes, by running the body phase of the given
  pipelines' steps (`Pipelines.Runner.run_body/4`) on the decoded body.
  `content_type` is the message's `Content-Type` value (or nil), handed to
  the steps in their context; a step may set a new one.

  Returns `{:ok, new_entity, rewritten, outcomes, new_content_type}` with
  the encoded result, the decoded one (what the recording shows as the
  body after the pipelines), and the `Content-Type` value to send in place
  of the message's (`put_content_type/2`), or nil when the steps left it
  as it was. A step that set only the content type comes back here too,
  with the original entity. `{:unchanged, outcomes}` when the steps leave
  body and content type as they were or would make the body larger than
  the cap (forward the original bytes and head), or `{:skip, reason}` when
  the steps did not run.

  `entity` is a binary or a `Plugin.Body` handle, and the encoded and
  decoded results come back in the form given. A file-backed entity the
  steps left as it was comes back as the same handle, unread here; a body
  a step changed comes back inline, or in the file the runner wrote it out
  to when the hold spools and it is over the threshold (`run_opts/2`),
  which the caller releases as it releases a decoded spool.
  """
  @spec rewrite(
          binary() | Body.t(),
          String.t() | nil,
          pos_integer() | hold(),
          [map()],
          side(),
          String.t() | nil
        ) ::
          {:ok, binary() | Body.t(), binary() | Body.t(), step_outcomes(), String.t() | nil}
          | {:unchanged, step_outcomes()}
          | {:skip, String.t()}
  def rewrite(entity, content_encoding, cap, pipelines, side, content_type \\ nil)
      when Body.is_body(entity) do
    case rewrite(
           entity,
           content_encoding,
           cap,
           pipelines,
           side,
           content_type,
           PipelineHook.exchange(nil)
         ) do
      {:ok, encoded, decoded, outcomes, new_type, _exchange} ->
        {:ok, encoded, decoded, outcomes, new_type}

      {:unchanged, outcomes, _exchange} ->
        {:unchanged, outcomes}

      {:skip, reason} ->
        {:skip, reason}
    end
  end

  @doc """
  `rewrite/6` within the exchange (`Pipelines.Runner.exchange/1`) the codec
  holds for the request: the steps see it and may write its variables and
  the head of this side's message. Every result but `{:skip, reason}`
  carries the exchange after the steps (`{:unchanged, outcomes, exchange}`
  keeps what they wrote besides the body, unless the body went over the
  cap, which undoes the steps). The codec applies a changed head
  (`exchange.request` / `exchange.response`) to the message it forwards.
  When a step answered or failed, the result is `{:unchanged, outcomes,
  exchange}` with the exchange's `stop` set (`Runner.stop/1`): the codec
  serves the answer or fails closed instead of forwarding.
  """
  @spec rewrite(
          binary() | Body.t(),
          String.t() | nil,
          pos_integer() | hold(),
          [map()],
          side(),
          String.t() | nil,
          PipelineHook.exchange()
        ) ::
          {:ok, binary() | Body.t(), binary() | Body.t(), step_outcomes(), String.t() | nil,
           PipelineHook.exchange()}
          | {:unchanged, step_outcomes(), PipelineHook.exchange()}
          | {:skip, String.t()}
  def rewrite(entity, content_encoding, hold, pipelines, side, content_type, exchange)
      when is_binary(entity) do
    case rewrite(
           Body.wrap(entity),
           content_encoding,
           hold,
           pipelines,
           side,
           content_type,
           exchange
         ) do
      {:ok, encoded, decoded, outcomes, new_type, new_exchange} ->
        {encoded, decoded} = read_back(encoded, decoded, new_exchange)
        {:ok, encoded, decoded, outcomes, new_type, new_exchange}

      other ->
        other
    end
  end

  def rewrite(entity, content_encoding, hold, pipelines, side, content_type, exchange)
      when Body.is_body(entity) do
    started = System.monotonic_time(:microsecond)

    entity
    |> rewrite_held(content_encoding, hold, pipelines, side, content_type, exchange)
    |> charge(phase(side), System.monotonic_time(:microsecond) - started)
  end

  # A binary given, a binary back: a result in a file (a decoded spool the
  # result carries, or the file the runner wrote a step's body out to,
  # which is both the encoded and the decoded body of an identity coding)
  # is read and released here, since nobody else holds its handle, unless
  # the exchange keeps it as its request body. Both are read before either
  # is released.
  defp read_back(encoded, decoded, exchange) do
    encoded_bytes = Body.read(encoded)
    decoded_bytes = if decoded == encoded, do: encoded_bytes, else: Body.read(decoded)

    for body <- Enum.uniq([encoded, decoded]),
        Body.file?(body) and not kept?(exchange, body),
        do: BodySpool.release_body(body)

    {encoded_bytes, decoded_bytes}
  end

  # What the phase cost the door, decoding, the steps and encoding, goes
  # on the exchange it hands back (`Pipelines.Runner.charge_phase/3`): the
  # exchange's `pipeline_time` is the phases' cost, not the steps' alone.
  defp charge({:ok, encoded, decoded, outcomes, type, exchange}, phase, us),
    do: {:ok, encoded, decoded, outcomes, type, PipelineHook.charge_phase(exchange, phase, us)}

  defp charge({:unchanged, outcomes, exchange}, phase, us),
    do: {:unchanged, outcomes, PipelineHook.charge_phase(exchange, phase, us)}

  defp charge(result, _phase, _us), do: result

  defp rewrite_held(entity, content_encoding, hold, pipelines, side, content_type, exchange) do
    coding = Compression.normalize_encoding(content_encoding)

    with :ok <- rewritable(coding),
         {:ok, decoded} <- decode(entity, coding, hold) do
      held = %{
        entity: entity,
        decoded: decoded,
        coding: coding,
        hold: hold,
        cap: written_cap(hold),
        pipelines: pipelines
      }

      pipelines
      |> run_decoded(side, held, content_type, exchange)
      |> release_decoded(entity, decoded)
    else
      # Not decoded within the hold (a chunked or compressed body the codec
      # could only measure by decoding), or not decodable at all: the body
      # is not held, and a refusing pipeline's body steps fail
      # (`unheld/5`), the size named when it is the hold's.
      {:skip, reason} ->
        unheld(pipelines, side, skip_reason(reason, hold, side), content_type, exchange)
    end
  end

  defp skip_reason(reason, hold, side) when is_map(hold) do
    if reason == over_body_reason(hold),
      do: Unheld.over_hold(hold, side),
      else: Unheld.from_reason(reason)
  end

  defp skip_reason(reason, _cap, _side), do: Unheld.from_reason(reason)

  defp run_decoded(pipelines, side, held, content_type, exchange) do
    result =
      PipelineHook.run_body(
        pipelines,
        phase(side),
        held.decoded,
        content_type,
        exchange,
        run_opts(held.hold, side)
      )

    # A request body leaves the proxy from here: the secret references
    # the steps left in it are resolved in the copy that is encoded and
    # sent, and in no other (`wire_body/2`). The decoded body the result
    # carries, which the recording and the step outcomes show, keeps them.
    case wire_body(result, side) do
      {:ok, wire} ->
        rewritten(result, wire, held, side, content_type, exchange)

      {:error, reason} ->
        {:unchanged, result.outcomes, secret_failure(result.exchange, reason, content_type)}
    end
    |> release_dropped(result.body, held)
  end

  # A file the runner wrote the steps' body out to (`Runner.run_body/6`'s
  # `spool:`) is the result's, so this codec's: released here when the
  # result does not carry it on (a step answered or failed, a body over
  # the cap, one that cannot be encoded again, a secret that cannot be
  # resolved), as `release_decoded/3` releases a decoded spool.
  defp release_dropped(outcome, body, %{entity: entity, decoded: decoded}) do
    if Body.file?(body) and body != entity and body != decoded and not carries?(outcome, body),
      do: BodySpool.release_body(body)

    outcome
  end

  defp finite_cap(cap) when is_integer(cap), do: cap
  defp finite_cap(_cap), do: nil

  # What the codec does with the steps' result: `wire` is the body as it
  # would be sent (`wire_body/2`).
  defp rewritten(result, wire, held, side, content_type, exchange) do
    %{entity: entity, decoded: decoded, coding: coding, hold: hold, cap: cap} = held
    pipelines = held.pipelines

    over_cap? =
      changed_over_cap?(result.body, wire, decoded, cap) and
        not warned_change?(
          pipelines,
          result.outcomes,
          max(Body.size(result.body), Body.size(wire))
        )

    case {result.body, result.outcomes, result.content_type, result.exchange} do
      # A step answered or failed: the codec acts on the exchange's stop
      # (`Runner.stop/1`); the body goes nowhere as the steps left it.
      {_body, outcomes, _type, new_exchange} when result.status != :cont ->
        {:unchanged, outcomes, new_exchange}

      {^decoded, outcomes, ^content_type, new_exchange} when wire == decoded ->
        {:unchanged, outcomes, new_exchange}

      # The cap bounds what is held, so it bounds the result too: a
      # replace or an append can make the body larger than the one read,
      # and so can a secret's value in place of its reference. The
      # original goes on, so every change the steps made is undone.
      # A step that leaves a body over the cap fails in a refusing pipeline
      # as it runs (`Runner.run_body/6`'s `cap:`); what is left here is a
      # bypassing pipeline's, or a request body whose secret references
      # resolve past the cap (`wire_body/2`).
      {new_body, outcomes, _new_type, new_exchange} when over_cap? ->
        size = max(Body.size(new_body), Body.size(wire))
        over = %{side: side, cap: cap, size: size, hold: hold, content_type: content_type}
        rewritten_over_cap(pipelines, outcomes, over, exchange, new_exchange)

      # Only the content type changed: the entity goes as it came.
      {^decoded, outcomes, new_type, new_exchange} when wire == decoded ->
        {:ok, entity, decoded, outcomes, new_type, new_exchange}

      {new_body, outcomes, new_type, new_exchange} ->
        case encode(wire, coding, hold) do
          {:ok, encoded} ->
            {:ok, encoded, new_body, outcomes, changed_type(new_type, content_type), new_exchange}

          {:skip, reason} ->
            not_encoded(pipelines, outcomes, reason, new_exchange, content_type)

          {:unheld, unheld} ->
            not_held(pipelines, outcomes, side, new_exchange, content_type, unheld)
        end
    end
  end

  # Only a body the steps changed is held to the cap: one held past the
  # number for an all-handle pipeline goes on as it came (`written_cap/1`).
  defp changed_over_cap?(body, wire, decoded, cap) do
    (body != decoded or wire != decoded) and (Body.size(body) > cap or Body.size(wire) > cap)
  end

  # The last change was made by a pipeline that warns (`over_limit`
  # "warn"): what it left goes on past the cap, as long as it is within
  # the instance's ceiling. Its step said so as it ran (`Runner`'s
  # `within_cap/3`).
  defp warned_change?(pipelines, outcomes, size) do
    case last_changer(pipelines, outcomes) do
      {pipeline, _outcome} ->
        PipelineHook.warns_over_limit?(pipeline) and size <= HeldDiskBudget.body_max_bytes()

      nil ->
        false
    end
  end

  # What the steps left is over the cap: undone when no refusing
  # pipeline's step made the last change (`exchange`, from before the
  # steps), else that step fails (`fail_after_steps/5`).
  defp rewritten_over_cap(pipelines, outcomes, over, exchange, new_exchange) do
    %{side: side, cap: cap, size: size} = over

    case refusing_changer(pipelines, outcomes) do
      nil ->
        Logger.info(
          "Body transformation skipped (#{side}): the rewritten body is " <>
            "#{size} bytes, over the #{cap}-byte cap"
        )

        {:unchanged, over_cap(outcomes, over_reason(over.hold)), exchange}

      changer ->
        message = "the #{side} body the steps left is #{size} bytes, over the #{cap}-byte cap"

        fail_after_steps(
          {"body_too_large", message, refused_status(side)},
          outcomes,
          changer,
          new_exchange,
          over.content_type
        )
    end
  end

  # What the steps left cannot be encoded again: the original goes on
  # (`{:skip, reason}`) unless a refusing pipeline's step made the last
  # change, which then fails.
  defp not_encoded(pipelines, outcomes, reason, new_exchange, content_type) do
    case refusing_changer(pipelines, outcomes) do
      nil ->
        {:skip, reason}

      changer ->
        fail_after_steps(
          {"body_unavailable", "the #{reason}", 502},
          outcomes,
          changer,
          new_exchange,
          content_type
        )
    end
  end

  # What the steps left is in a file and cannot be compressed again for
  # want of room (`encode/3`): the disk budget or a write for the spool it
  # is compressed into (`Unheld.spool/1`), or the held-bytes budget for a
  # file read whole (`Unheld.budget/0`). As a hold that cannot be held,
  # the original goes on for a bypassing pipeline, and a refusing
  # pipeline's step fails `body_unavailable`, 503 with `Retry-After` on
  # the request side for the instance's load.
  defp not_held(pipelines, outcomes, side, new_exchange, content_type, unheld) do
    case refusing_changer(pipelines, outcomes) do
      nil ->
        {:skip, unheld.reason}

      changer ->
        fail_after_steps(
          {Unheld.error_type(unheld),
           "the body the steps left cannot be compressed again: #{unheld.message}",
           Unheld.status(unheld, side)},
          outcomes,
          changer,
          new_exchange,
          content_type,
          retry_after_ms: Unheld.retry_after_ms(unheld, side)
        )
    end
  end

  # The step whose change cannot be sent, when its pipeline refuses that:
  # the last step that changed the body, in the last pipeline one changed
  # it in. `{pipeline, outcome}`, or nil when no refusing pipeline's step
  # changed it (a bypassing pipeline's change is undone, as before).
  defp refusing_changer(pipelines, outcomes) do
    case last_changer(pipelines, outcomes) do
      {pipeline, _outcome} = changer ->
        if PipelineHook.refuses_unheld?(pipeline), do: changer

      nil ->
        nil
    end
  end

  # The last step that changed the body, in the last pipeline one changed
  # it in, with its pipeline.
  defp last_changer(pipelines, outcomes) do
    pipelines
    |> Enum.zip(outcomes)
    |> Enum.reverse()
    |> Enum.find_value(fn {pipeline, steps} ->
      case steps |> Enum.reverse() |> Enum.find(&(&1.outcome == :applied)) do
        nil -> nil
        outcome -> {pipeline, outcome}
      end
    end)
  end

  # The steps ran, but what they left cannot be sent (over the cap once
  # its secret references resolve, or not encodable again): the step that
  # made the last change fails with `error`, and the exchange fails closed
  # with it, as for a secret that cannot be resolved (`secret_failure/3`):
  # its body is gone from the phase, so no On error can run on it. The
  # body goes nowhere.
  defp fail_after_steps(
         {type, message, status},
         outcomes,
         {pipeline, failed},
         exchange,
         content_type,
         opts \\ []
       ) do
    error =
      PipelineHook.new_error(type, message,
        status: status,
        step_id: Map.get(failed, :id),
        pipeline_id: PipelineHook.key(pipeline),
        retry_after_ms: Keyword.get(opts, :retry_after_ms)
      )

    Logger.warning(
      "Body steps of pipeline #{inspect(Map.get(pipeline, :name))} failed after they ran: " <>
        "#{error.type}: #{error.message}"
    )

    outcomes =
      Enum.map(outcomes, fn steps ->
        Enum.map(steps, fn
          ^failed ->
            Map.merge(failed, %{outcome: :failed, error: error.message, error_type: error.type})

          outcome ->
            outcome
        end)
      end)

    request = Map.get(exchange, :request)
    type = PipelineHook.fail_closed_type(request, request, content_type)

    stop = %{
      status: :error,
      answer: nil,
      error: error,
      pipeline_id: error.pipeline_id,
      step_id: error.step_id,
      handled_by: nil,
      fail_closed_type: type,
      fail_closed_answer: PipelineHook.fail_closed_answer(error, request, type)
    }

    {:unchanged, outcomes, Map.put(exchange, :stop, stop)}
  end

  # A decoded body spooled apart from the entity (a compressed file,
  # `decode/3`) is released here unless the result carries it on: as the
  # decoded body to record, or as the request body the exchange keeps for
  # the response (`Runner.keep_request_body?/1`), whose owner is the codec.
  defp release_decoded(result, entity, decoded) do
    if decoded != entity and Body.file?(decoded) and not carries?(result, decoded),
      do: BodySpool.release_body(decoded)

    result
  end

  defp carries?({:ok, _encoded, decoded, _outcomes, _type, exchange}, body),
    do: decoded == body or kept?(exchange, body)

  defp carries?({:unchanged, _outcomes, exchange}, body), do: kept?(exchange, body)
  defp carries?(_result, _body), do: false

  defp kept?(exchange, body), do: Map.get(exchange, :request_body) == body

  # The body as it goes to the upstream: a request body the steps let go
  # on, with the secret references stamped with the exchange's token
  # resolved (`Pipelines.WireSecrets`). `{:error, reason}` (logged) for one
  # that cannot be resolved. A response body goes to the client as the
  # steps left it, its references already unstamped (`Runner.run_body/6`),
  # and a body after a step answered or failed goes nowhere.
  # A body still in a file goes as it is, unresolved: it is one no step
  # changed; one a Script run per record wrote to a file of its own
  # (`Plugins.Script`'s `file_run?/4`), which that run takes only for a
  # script that reads no tenant variable; or one the runner wrote a step's
  # body out to, which it does only for bytes without a mark
  # (`WireSecrets.may_hold_stamp?/1`, `Runner`'s `settle_body/4`). None
  # holds a reference a step stamped. A
  # Request step's call may carry its caller's in it: the forward door
  # resolves those after the steps (`H1PoolForwarder`'s
  # `resolve_after_body_steps/3`).
  defp wire_body(%{status: :cont, body: {:file, _path, _size} = body}, :request), do: {:ok, body}

  defp wire_body(%{status: :cont, body: {:inline, body}, exchange: exchange}, :request) do
    request = Map.get(exchange, :request) || %{}

    case PipelineHook.resolve_body(
           body,
           PipelineHook.secret_owner(Map.get(request, :tenant_id), Map.get(request, :auth_info)),
           Map.get(request, :secret_token)
         ) do
      {:ok, resolved} ->
        {:ok, {:inline, resolved}}

      {:error, reason} = error ->
        Logger.error("Secret reference in a request body could not be resolved: #{reason}")
        error
    end
  end

  defp wire_body(result, _side), do: {:ok, result.body}

  # The exchange failed closed for a secret its request body names that
  # cannot be resolved: the stop a failed step leaves (`Runner.stop/1`), so
  # the codec sends the fail-closed answer and contacts no upstream. The error
  # names the reference, never a value.
  defp secret_failure(exchange, reason, content_type) do
    request = Map.get(exchange, :request)
    type = PipelineHook.fail_closed_type(request, request, content_type)
    error = PipelineHook.new_error("connection", reason, status: 502)

    Map.put(exchange, :stop, %{
      status: :error,
      answer: nil,
      error: error,
      pipeline_id: nil,
      step_id: nil,
      handled_by: nil,
      fail_closed_type: type,
      fail_closed_answer: PipelineHook.fail_closed_answer(error, request, type)
    })
  end

  @doc """
  A request body no step holds, with the secret references stamped with
  `token` resolved for `tenant_id` (a `PipelineHook.secret_owner/2`, so in
  the request's environment) where it is about to leave the proxy
  (`Pipelines.WireSecrets`): a Request step's call, which arrives over the
  loopback unresolved (`Proxy.ForwardCall`), stamped with its parent
  exchange's token, which the call's exchange takes as its own. The
  entity (a binary, or the body as the codec held it, `Plugin.Body`) is
  decoded within `cap`, resolved and encoded again with the same coding;
  the result is a binary. `:unchanged`
  when it holds no reference; `{:skip, reason}` when it cannot be decoded
  or encoded, as `rewrite/7` says it; `{:error, message}` when a
  reference names a secret that cannot be resolved.
  """
  @spec resolve_secrets(
          binary() | Body.t(),
          String.t() | nil,
          pos_integer(),
          PipelineHook.secret_owner(),
          PipelineHook.token()
        ) ::
          {:ok, binary()} | :unchanged | {:skip, String.t()} | {:error, String.t()}
  def resolve_secrets(entity, content_encoding, cap, tenant_id, token)
      when Body.is_body(entity) do
    coding = Compression.normalize_encoding(content_encoding)

    with :ok <- rewritable(coding),
         {:ok, held} <- decode(Body.wrap(entity), coding, cap) do
      decoded = Body.read(held)

      if PipelineHook.references?(decoded) do
        case PipelineHook.resolve_body(decoded, tenant_id, token) do
          {:ok, ^decoded} -> :unchanged
          {:ok, resolved} -> resolved |> encode(coding, nil) |> unwrap_encoded()
          {:error, _reason} = error -> error
        end
      else
        :unchanged
      end
    end
  end

  @doc """
  What becomes of a body the codec could not hold for the steps. `reason`
  says why (`BodyRewrite.Unheld`, or the wording a codec records, which
  `Unheld.from_reason/1` classifies):

    * the message has no body (`:absent`: a request without one, a HEAD,
      204 or 304 response): nothing is refused. `{:skip, reason}` as
      always, unless the phase must run without it
      (`Runner.runs_unheld?/3`): a step that requires the body runs on the
      request side, told the body is absent (`absent: true`, the step's
      `body_absent?`), and Validate fails there, and a step that answers or fails
      wherever the walk reaches it (Respond, Fail) runs;
    * the body is there but not held (`:size`: over the tenant's cap or a
      pipeline's limit; `:unavailable`: body transformations off, a coding
      the proxy cannot decode, an event stream, a `206`, the held-bytes
      budget, a failed spool): in each pipeline that refuses it
      (`over_limit` not `"bypass"`, `Runner.refuses_unheld?/1`) and has a
      step that holds the body (`Runner.holding_body_steps?/2`), the first
      such step the walk reaches fails, with `body_too_large` (413 for a
      request body, 502 for a response body) or `body_unavailable` (502),
      the message naming the reason, so its policy, a try or On error
      decides what the client gets. A bypassing pipeline's body steps are
      skipped with the reason, as before, and the message goes on as it
      came; a Validate in it still fails;
    * the body is over the instance's ceiling on a held body (`:ceiling`,
      a coded body that decodes past it): refused as one read past it is
      (`refused/5`), whatever the pipelines' `over_limit` and the steps.

  The phase runs without the body (`Runner.run_body/6`'s `unheld:`, and
  `refused:` for the refusing pipelines) and the result is
  `{:unchanged, outcomes, exchange}`, with the exchange's stop set when a
  step answered or failed, which the codec acts on as on any body step's.
  `{:skip, reason}` when no step had to run. The original bytes are never
  changed.
  """
  @spec unheld(
          [map()],
          side(),
          Unheld.t() | String.t(),
          String.t() | nil,
          PipelineHook.exchange() | nil
        ) ::
          {:unchanged, step_outcomes(), PipelineHook.exchange()} | {:skip, String.t()}
  def unheld(pipelines, side, reason, content_type \\ nil, exchange \\ nil) do
    case Unheld.from_reason(reason) do
      %Unheld{kind: :absent} = unheld when side == :request ->
        run_without_body(pipelines, side, unheld.reason, content_type, exchange, absent: true)

      %Unheld{kind: :absent} = unheld ->
        run_without_body(pipelines, side, unheld.reason, content_type, exchange, bodiless: true)

      # Past the ceiling (a coded body that decodes past it): refused
      # whatever the steps did, as a body read past it is (`refused/5`).
      %Unheld{cause: :ceiling} = unheld ->
        pipelines
        |> refuse_unheld(side, unheld, content_type, exchange, true)
        |> past_ceiling(%{ceiling?: true}, side, unheld)

      %Unheld{} = unheld ->
        refuse_unheld(pipelines, side, unheld, content_type, exchange, false)
    end
  end

  @doc """
  `unheld/5` for a message that has no body by the protocol (`reason`: a
  204, a 304, the response to a HEAD): only the steps that answer or fail
  wherever the walk reaches them run, since a step that requires the body
  has none to check. Nothing is refused.
  """
  @spec bodiless(
          [map()],
          side(),
          Unheld.t() | String.t(),
          String.t() | nil,
          PipelineHook.exchange() | nil
        ) ::
          {:unchanged, step_outcomes(), PipelineHook.exchange()} | {:skip, String.t()}
  def bodiless(pipelines, side, reason, content_type \\ nil, exchange \\ nil) do
    reason = Unheld.from_reason(reason).reason
    run_without_body(pipelines, side, reason, content_type, exchange, bodiless: true)
  end

  @doc """
  What becomes of a body over the hold of a pipeline that refuses it
  (`hold_cap/3` gave `over_limit: :refuse`): `unheld/5` for a body over
  that hold (`Unheld.over_hold/2`), over the applied pipelines that take
  this side's body (`pipelines_for/2`). Every refusing pipeline with a
  step that holds the body is over its own limit or the tenant's cap too,
  since the hold is the largest of them; its body steps fail with
  `body_too_large`. The phase always runs, so the result is always
  `{:unchanged, outcomes, exchange}`. No stop means every refusing step was
  under `continue`, or no pipeline refuses: the body goes on untouched.
  """
  @spec refused([map()], side(), hold(), String.t() | nil, PipelineHook.exchange() | nil) ::
          {:unchanged, step_outcomes(), PipelineHook.exchange()}
  def refused(pipelines, side, hold, content_type, exchange) do
    unheld = Unheld.over_hold(hold, side)

    pipelines
    |> pipelines_for(side)
    |> refuse_unheld(side, unheld, content_type, exchange, true)
    |> past_ceiling(hold, side, unheld)
  end

  # Over the ceiling the body is refused whatever the steps did: the
  # pipelines' steps ran (an On error or a catch may shape the answer), but
  # when they left no stop, or one that answers 2xx or 3xx, the codec
  # refuses itself, with the refusal's status (413, 502), since what was
  # read of the body is gone and nothing can go on.
  defp past_ceiling({:unchanged, outcomes, exchange}, %{ceiling?: true}, side, unheld) do
    exchange =
      if refusing_stop?(exchange && Map.get(exchange, :stop)),
        do: exchange,
        else: codec_refusal(exchange, unheld, side)

    {:unchanged, outcomes, exchange}
  end

  defp past_ceiling(result, _hold, _side, _unheld), do: result

  @doc """
  The exchange with the stop of a body the codec refuses itself, with
  `unheld`'s error type, message, status and `Retry-After`
  (`PipelineHook.refused_phase/5`): one past the ceiling that the steps
  left going on, or one whose spool lost bytes it had taken.
  """
  @spec codec_refusal(PipelineHook.exchange() | nil, Unheld.t(), side()) ::
          PipelineHook.exchange()
  def codec_refusal(exchange, %Unheld{} = unheld, side) do
    PipelineHook.refused_phase(
      exchange,
      Unheld.error_type(unheld),
      unheld.message,
      Unheld.status(unheld, side),
      retry_after_ms: Unheld.retry_after_ms(unheld, side)
    )
  end

  defp refusing_stop?(%{status: :error}), do: true

  defp refusing_stop?(%{status: :respond, answer: %{status: status}}) when is_integer(status),
    do: status >= 400

  defp refusing_stop?(_stop), do: false

  @doc "The status a refused body asks for: 413 for a request body, 502 for a response body."
  @spec refused_status(side()) :: 413 | 502
  def refused_status(:request), do: 413
  def refused_status(:response), do: 502

  # `always?`: the phase runs even when no pipeline refuses and no step
  # must run (`refused/5`, whose callers act on its exchange).
  #
  # The refusal goes with the phase whenever it runs, its `pipelines` the
  # flows that refuse and hold the body (none, when no flow does): an error
  # a step raises still reaches On error, and a handler refuses by its own
  # pipeline's `over_limit` (`Runner.handle_error/6`).
  defp refuse_unheld(pipelines, side, %Unheld{} = unheld, content_type, exchange, always?) do
    phase = phase(side)

    ids =
      for pipeline <- pipelines,
          PipelineHook.refuses_unheld?(pipeline),
          PipelineHook.holding_body_steps?([pipeline], phase),
          do: PipelineHook.key(pipeline)

    refused = [
      unheld: unheld.reason,
      refused: %{
        type: Unheld.error_type(unheld),
        message: unheld.message,
        status: Unheld.status(unheld, side),
        retry_after_ms: Unheld.retry_after_ms(unheld, side),
        pipelines: ids
      }
    ]

    cond do
      ids != [] ->
        result = PipelineHook.run_body(pipelines, phase, <<>>, content_type, exchange, refused)
        log_refusal(result.exchange, side, unheld)
        {:unchanged, result.outcomes, result.exchange}

      always? ->
        result = PipelineHook.run_body(pipelines, phase, <<>>, content_type, exchange, refused)
        {:unchanged, result.outcomes, result.exchange}

      true ->
        run_without_body(pipelines, side, unheld.reason, content_type, exchange, refused)
    end
  end

  # A refusal that ended the exchange's steps is a warning: a pipeline's
  # body step could not run. One every refusing step took under `continue`
  # is the info a skip is.
  defp log_refusal(exchange, side, unheld) do
    case PipelineHook.stop(exchange) do
      %{status: status, error: error} when status in [:error, :respond] and not is_nil(error) ->
        Logger.warning(
          "Body #{side} not held (#{unheld.reason}): pipeline #{inspect(error.pipeline_id)} " <>
            "step #{inspect(error.step_id)} failed #{error.type}: #{error.message}"
        )

      _ ->
        Logger.info("Body #{side} not held (#{unheld.reason}); no refusing step stopped it")
    end
  end

  defp run_without_body(pipelines, side, reason, content_type, exchange, opts) do
    phase = phase(side)

    if PipelineHook.runs_unheld?(pipelines, phase, opts) do
      Logger.info(
        "Body #{side} not held (#{reason}); a step must run, so the phase runs without it"
      )

      result =
        PipelineHook.run_body(
          pipelines,
          phase,
          <<>>,
          content_type,
          exchange,
          Keyword.put_new(opts, :unheld, reason)
        )

      {:unchanged, result.outcomes, result.exchange}
    else
      {:skip, reason}
    end
  end

  defp changed_type(same, same), do: nil
  defp changed_type(new_type, _content_type), do: new_type

  @doc """
  `headers` with `Content-Type: value` in place of the content type they
  carry: the first such header keeps its place and its name's case, any
  further one goes. Without one, the header is appended, named
  `content-type` when every name in the list is lower case (HTTP/2, a
  lower-cased list) and `Content-Type` otherwise. `nil` leaves the headers
  as they are.
  """
  @spec put_content_type([{String.t(), String.t()}], String.t() | nil) ::
          [{String.t(), String.t()}]
  def put_content_type(headers, nil), do: headers

  def put_content_type(headers, value) when is_list(headers) and is_binary(value) do
    {headers, found?} =
      Enum.flat_map_reduce(headers, false, fn {name, _old} = header, found? ->
        cond do
          not HeaderUtils.lower?(to_string(name), "content-type") -> {[header], found?}
          found? -> {[], true}
          true -> {[{name, value}], true}
        end
      end)

    if found?, do: headers, else: headers ++ [{content_type_name(headers), value}]
  end

  defp content_type_name(headers) do
    lower? =
      Enum.all?(headers, fn {name, _value} ->
        name = to_string(name)
        name == HeaderUtils.downcase(name)
      end)

    if lower?, do: "content-type", else: "Content-Type"
  end

  @doc """
  Why a body was not held, in `Unheld.over_hold/2`'s wording: "body over
  the ceiling" at the instance's ceiling, "body over the limit" when the
  hold is a pipeline's, "body over the cap" when it is the tenant's.
  """
  @spec over_body_reason(hold() | pos_integer()) :: String.t()
  def over_body_reason(hold), do: Unheld.over_hold(hold, :request).reason

  defp over_reason(%{source: {:pipeline, _}}), do: @over_limit
  defp over_reason(_hold), do: @over_cap

  # Applied steps had their change undone; failed ones keep their error.
  defp over_cap(outcomes, reason) do
    Enum.map(outcomes, fn pipeline_outcomes ->
      Enum.map(pipeline_outcomes, fn
        %{outcome: :applied} = outcome ->
          %{outcome | outcome: :skipped, summary: %{reason: reason}}

        outcome ->
          outcome
      end)
    end)
  end

  @doc """
  Whether a side's body can stream through `pipelines`' body steps instead
  of being held (`Runner.plan_body/4`): only an uncoded body (no
  `content-encoding`, or `identity`), since there is no streaming encoder
  to put a coding back. A hold that refuses a body over a pipeline's
  limit (`hold:`, from `hold_cap/3`) holds too: a streamed body is never
  measured against it. A hold at the instance's ceiling (`ceiling?`, a
  pipeline's `body_max_bytes` of 0) does not: the ceiling bounds what is
  held, not what streams through. Since the largest limit sets the hold, a
  cascade with one pipeline at 0 streams, whatever the other pipelines'
  limits. A hold raised past the number for an all-handle pipeline
  decides by its `number`; one raised for a pipeline that warns
  (`warn?`) always holds. `{:stream, plan}` or
  `{:hold, reason}`; the codec asks this only for a body it would
  otherwise hold.
  """
  @spec stream_or_hold(
          [map()],
          side(),
          String.t() | nil,
          String.t() | nil,
          PipelineHook.exchange() | nil,
          keyword()
        ) :: {:stream, map()} | {:hold, String.t()}
  def stream_or_hold(pipelines, side, content_encoding, content_type, exchange, opts \\ []) do
    # A hold raised for an all-handle pipeline decides by the number it
    # carries, as the hold would have been without it.
    hold =
      case Keyword.get(opts, :hold) do
        %{warn?: true} = hold -> hold
        %{number: number} -> number
        hold -> hold
      end

    case {Compression.normalize_encoding(content_encoding), hold} do
      # A pipeline that warns measures every body against the number, so
      # every body is held whole for it.
      {_coding, %{warn?: true}} ->
        {:hold, "a pipeline warns on bodies over its limit"}

      # The ceiling bounds what is held, not what streams through.
      {"identity", %{ceiling?: true}} ->
        PipelineHook.plan_body(pipelines, phase(side), exchange, content_type)

      {"identity", %{over_limit: :refuse}} ->
        {:hold, "a pipeline refuses bodies over its limit"}

      {"identity", _hold} ->
        PipelineHook.plan_body(pipelines, phase(side), exchange, content_type)

      {coding, _hold} ->
        {:hold, "the body is coded (#{coding})"}
    end
  end

  @doc """
  A side's body outcome on the exchange's metadata: on the executions of
  the applied pipelines (`record_outcome/3`), and as how the body went
  through them (`ExchangeMetadata`'s `body`): held whole for its steps, or
  streamed through them. A skipped body phase says nothing of the body.
  """
  @spec record_on(ExchangeMetadata.t(), side(), outcome()) :: ExchangeMetadata.t()
  def record_on(%ExchangeMetadata{} = meta, side, outcome) do
    meta
    |> ExchangeMetadata.update_pipelines(&record_outcome(&1, side, outcome))
    |> ExchangeMetadata.add(:body, body_facts(side, outcome))
  end

  defp body_facts(side, {status, _outcomes}) when status in [:applied, :unchanged],
    do: [if(side == :request, do: :request_held, else: :response_held)]

  defp body_facts(side, {:streamed, _outcomes}),
    do: [if(side == :request, do: :request_streamed, else: :response_streamed)]

  defp body_facts(_side, {:skipped, _reason}), do: []

  @doc """
  Records what became of one side's body in the execution data the
  recorder writes, for every pipeline in `pipelines` with a step that
  asked for that side, and the body-phase outcomes of every pipeline the
  phase ran over (an earlier one's On error included). `outcome` is what
  `rewrite/6` returned for `pipelines_for(pipelines, side)`, in that order.

  `summary.body.<side>` says what became of the body. Each step that ran
  gets its outcome in its `summary.steps` entry under the body phase
  (`request_body`, `response_body`), as the response head phase does
  (`Pipelines.StepOutcomes`), and a failed step marks the execution failed
  with its error.
  """
  @spec record_outcome([map()], side(), outcome()) :: [map()]
  def record_outcome(pipelines, side, outcome) when is_list(pipelines) do
    ran = pipelines_for(pipelines, side)
    per_pipeline = per_pipeline_outcome(ran, outcome)

    pipelines
    |> Enum.map(fn pipeline ->
      with true <- asks?(pipeline, side),
           {:ok, described} <- Map.fetch(per_pipeline, pipeline_key(pipeline)),
           %{summary: %{} = summary} = execution_data <- Map.get(pipeline, :execution_data) do
        body = summary |> Map.get(:body, %{}) |> Map.put(side, described)

        Map.put(pipeline, :execution_data, %{
          execution_data
          | summary: Map.put(summary, :body, body)
        })
      else
        _ -> pipeline
      end
    end)
    |> PipelineHook.record_outcomes(phase(side), step_outcomes(ran, outcome))
  end

  @doc """
  The pipeline meta and the termination for a streamed body whose filter
  failed (`Pipelines.Runner.stream_failed/2`): the failed step and its
  error go on the executions as a held step's failure does
  (`record_outcome/3`, then the stop through
  `LocalAnswer.put_recording/2`, so the execution is unsuccessful with
  `summary.error`). The termination (`Streaming.Termination.classify/1`)
  names who is to blame: bytes the step could not read
  (`Runner.stream_body_failure?/1`) are the sender's, the client's for a
  request (`{:stream_filter_failed, error}`) and the upstream's for a
  response (`{:upstream_body_unreadable, error}`); any other failure is
  the pipeline's (`{:pipeline_failed, error}`). A nil meta stays nil.
  """
  @spec record_stream_failure(
          map() | nil,
          side(),
          %{outcomes: list()},
          PipelineHook.stream_failure()
        ) ::
          {map() | nil, term()}
  def record_stream_failure(%ExchangeMetadata{} = meta, side, plan, failure) do
    {outcomes, stop} = PipelineHook.stream_failed(plan.outcomes, failure)

    meta =
      meta
      |> record_on(side, {:streamed, outcomes})
      |> LocalAnswer.put_recording(stop)

    {meta, stream_failure_termination(side, failure)}
  end

  defp stream_failure_termination(side, %{error: error} = failure) do
    cond do
      not PipelineHook.stream_body_failure?(failure) -> {:pipeline_failed, error}
      side == :request -> {:stream_filter_failed, error}
      true -> {:upstream_body_unreadable, error}
    end
  end

  defp step_outcomes(asking, {status, outcomes})
       when status in [:applied, :unchanged, :streamed] do
    asking
    |> Enum.zip(outcomes)
    |> Map.new(fn {pipeline, steps} -> {PipelineHook.key(pipeline), steps} end)
  end

  defp step_outcomes(_asking, {:skipped, _reason}), do: %{}

  defp per_pipeline_outcome(asking, {:skipped, reason}),
    do: Map.new(asking, &{pipeline_key(&1), %{status: "skipped", reason: reason}})

  defp per_pipeline_outcome(asking, {status, outcomes})
       when status in [:applied, :unchanged, :streamed] do
    asking
    |> Enum.zip(outcomes)
    |> Map.new(fn {pipeline, steps} ->
      {pipeline_key(pipeline), describe(status, steps)}
    end)
  end

  defp describe(status, steps) do
    case over_cap_reason(steps) do
      nil -> describe_ran(status, steps)
      reason -> %{status: "skipped", reason: reason}
    end
  end

  defp over_cap_reason(steps) do
    Enum.find_value(steps, fn
      %{outcome: :skipped, summary: %{reason: reason}} when reason in [@over_cap, @over_limit] ->
        reason

      _ ->
        nil
    end)
  end

  defp describe_ran(status, steps) do
    failed = Enum.filter(steps, &(&1.outcome == :failed))

    base = %{
      status: if(failed == [], do: Atom.to_string(status), else: "failed"),
      skipped:
        steps |> Enum.flat_map(&(get_in(&1, [:summary, :skipped]) || [])) |> describe_skips()
    }

    case failed do
      [] -> base
      [first | _] -> Map.put(base, :error, first.error)
    end
  end

  defp describe_skips(skipped),
    do: Enum.map(skipped, &%{action: Map.get(&1, :action), reason: Map.get(&1, :reason)})

  defp pipeline_key(pipeline), do: PipelineHook.key(pipeline)

  defp phase(:request), do: :request_body
  defp phase(:response), do: :response_body

  @doc """
  Keeps a rewritten body, decoded, in the pipeline meta the recorder reads
  (`rewritten_bodies`), so the exchange can show the body before and after
  the pipelines. `Streaming.Recording` hands it to the recorder. `size`
  is the whole body's when `body` is only its start (a streamed body's
  as-sent spool cut at the recording limit, `BodySpool.to_recorded_body/1`),
  and the recorder then stores it as a body over the limit.
  """
  @spec put_rewritten(
          map(),
          :request | :response,
          binary() | Body.t(),
          String.t() | nil,
          non_neg_integer() | nil
        ) :: map()
  def put_rewritten(%ExchangeMetadata{} = meta, side, body, content_type, size \\ nil) do
    entry = %{body: body, content_type: content_type}
    entry = if is_integer(size), do: Map.put(entry, :size, size), else: entry
    %{meta | rewritten_bodies: Map.put(meta.rewritten_bodies, side, entry)}
  end

  @doc """
  The reason a body in `content_encoding` (a header value, or nil) cannot
  be decoded for the steps (`BodyRewrite.Unheld.coding/1`), or nil when it
  can: an unknown coding, or several.
  """
  @spec undecodable_coding(String.t() | nil) :: Unheld.t() | nil
  def undecodable_coding(content_encoding) do
    case Compression.normalize_encoding(content_encoding) do
      coding when coding in @rewritable_codings -> nil
      coding -> Unheld.coding(coding)
    end
  end

  defp rewritable(coding) when coding in @rewritable_codings, do: :ok
  defp rewritable(coding), do: {:skip, Unheld.coding(coding).reason}

  # Decoded within the cap, as a handle: an identity entity is its own
  # decoded body (a file stays unread); a coded one is decoded chunk by
  # chunk into a spool of its own when the codec gave the hold one
  # (`hold.spool`, `Proxy.BodySpool` options), so a small entity that
  # inflates past the threshold spools too; else into memory.
  defp decode(entity, coding, hold) do
    cap = cap_bytes(hold)

    if coding == "identity" and Body.size(entity) > cap,
      do: {:skip, over_body_reason(hold)},
      else: decode_capped(entity, coding, hold, cap)
  end

  defp decode_capped(entity, "identity", _hold, _cap), do: {:ok, entity}

  defp decode_capped(entity, coding, %{spool: opts} = hold, cap) when is_list(opts) do
    side = Keyword.fetch!(opts, :side)
    spool = BodySpool.open(Keyword.put(opts, :side, "#{side}-decoded"))
    {:ok, stream} = Compression.streaming_decompress_init(coding)

    case decode_into(Body.stream(entity), stream, spool, cap) do
      {:ok, spool} ->
        spooled(spool)

      {:error, reason, spool} ->
        BodySpool.discard(spool)

        case reason do
          :over_cap -> {:skip, over_body_reason(hold)}
          cause when cause in [:spool_failed, :disk_budget] -> {:skip, Unheld.spool(cause).reason}
          other -> {:skip, Unheld.undecodable(other).reason}
        end
    end
  end

  defp decode_capped(entity, coding, hold, cap) do
    case Compression.decompress_capped(Body.read(entity), coding, cap) do
      {:ok, decoded} when byte_size(decoded) > cap -> {:skip, over_body_reason(hold)}
      {:ok, decoded} -> {:ok, {:inline, decoded}}
      {:error, :decompressed_too_large} -> {:skip, over_body_reason(hold)}
      {:error, reason} -> {:skip, Unheld.undecodable(reason).reason}
    end
  end

  # Feeds the decoder chunk by chunk, each one's output capped at what the
  # cap leaves; a stream that does not finish cleanly (truncated) is an
  # error, as in `Compression.decompress_capped/3`.
  defp decode_into(chunks, stream, spool, cap) do
    {result, stream} =
      Enum.reduce_while(chunks, {{:ok, spool}, stream}, fn chunk, {{:ok, spool}, stream} ->
        left = cap - BodySpool.size(spool)
        out_cap = chunk_output_cap(left)

        case Compression.streaming_decompress_chunk_capped(stream, chunk, out_cap) do
          {:ok, decoded, stream} ->
            spool |> feed_decoded(decoded, cap) |> step(stream)

          {:capped, _prefix, stream} ->
            {:halt, {{:error, capped_reason(left, out_cap), spool}, stream}}

          {:error, reason} ->
            {:halt, {{:error, reason, spool}, stream}}
        end
      end)

    case {result, Compression.streaming_decompress_finish(stream)} do
      {{:ok, spool}, :ok} -> {:ok, spool}
      {{:ok, spool}, {:error, reason}} -> {:error, reason, spool}
      {error, _finished} -> error
    end
  end

  defp step({cont_or_halt, result}, stream), do: {cont_or_halt, {result, stream}}

  # What one input chunk may decode to: what the cap leaves, at most
  # `Defaults.in_memory_hold_max_bytes/0` (the output is in memory until
  # fed to the spool; more from one chunk is a decompression bomb, whatever
  # the cap, which may be the ceiling's gigabyte).
  defp chunk_output_cap(left), do: left |> max(1) |> min(Defaults.in_memory_hold_max_bytes())

  # Capped at what the cap left: over the cap; capped below it: one chunk
  # inflated too far.
  defp capped_reason(left, out_cap) when out_cap >= left, do: :over_cap
  defp capped_reason(_left, _out_cap), do: :inflates_too_far

  defp feed_decoded(spool, decoded, cap) do
    case BodySpool.feed(spool, decoded) do
      {:ok, spool} ->
        if BodySpool.size(spool) > cap,
          do: {:halt, {:error, :over_cap, spool}},
          else: {:cont, {:ok, spool}}

      {:error, cause, _recovered} ->
        {:halt, {:error, cause, spool}}
    end
  end

  defp spooled(spool) do
    case BodySpool.to_body(spool) do
      {:ok, body} -> {:ok, body}
      {:error, :spool_failed} -> {:skip, Unheld.spool_failed().reason}
    end
  end

  defp unwrap_encoded({:ok, body}), do: {:ok, Body.read(Body.wrap(body))}
  defp unwrap_encoded(other), do: other

  defp encode(body, "identity", _hold), do: {:ok, body}

  # A body in a file (one the runner wrote a step's body out to, or a step
  # edited over its file) is compressed again as it is read, a chunk at a
  # time (`Compression.streaming_compress_init/2`), into a spool of its own
  # (`BodySpool.open_encoded/1`, from the hold's spool options): what is
  # held in memory is a chunk and the compressor's state, never the body
  # or its output, and no claim is taken for it. The output under 64 KiB
  # comes back inline, a larger one as the file, which the caller holds
  # with the exchange's other files. A disk budget with no room or a
  # failed write is `{:unheld, Unheld.spool(cause)}` (`not_held/6`).
  #
  # A file with no spool options (none of the codecs makes one) is read
  # whole, under a claim on the held-bytes budget for it and its output
  # (twice its size); a refusal is `{:unheld, Unheld.budget()}`. It does not
  # wait, as `claim_hold/2` does not: this runs in the codec's process,
  # which an HTTP/2 connection's streams share.
  defp encode({:file, _path, size} = body, coding, %{spool: [_ | _] = opts}) do
    case Compression.streaming_compress_init(coding,
           brotli_quality: @brotli_quality,
           size_hint: size
         ) do
      {:ok, stream} ->
        encode_streamed(body, stream, BodySpool.open_encoded(opts))

      {:error, reason} ->
        {:skip, "body cannot be encoded again (#{inspect(reason)})"}
    end
  end

  defp encode(body, coding, _hold) do
    case claim_encoding(body) do
      {:ok, claim} ->
        try do
          case Compression.compress(Body.read(Body.wrap(body)), coding,
                 brotli_quality: @brotli_quality
               ) do
            {:ok, encoded} -> {:ok, {:inline, encoded}}
            {:error, reason} -> {:skip, "body cannot be encoded again (#{inspect(reason)})"}
          end
        after
          HeldBytesBudget.release(claim)
        end

      {:error, :budget_exhausted} ->
        {:unheld, Unheld.budget()}
    end
  end

  defp claim_encoding({:file, _path, size}), do: HeldBytesBudget.claim(2 * size)
  defp claim_encoding(_body), do: {:ok, nil}

  # The source is read here, not through `Body.stream/1`, which raises on
  # a read error: every failure, a read's included, comes back with the
  # spool as it stands, whose spill may have given it a file the opening
  # spool does not name, and with the compressor, both given up.
  defp encode_streamed({:file, path, _size}, stream, spool) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          encode_from(fd, stream, spool)
        after
          File.close(fd)
        end

      {:error, reason} ->
        encode_failed({:read, reason}, stream, spool)
    end
  end

  defp encode_from(fd, stream, spool) do
    case :file.read(fd, @encode_read_bytes) do
      {:ok, chunk} ->
        with {:ok, out, stream} <- compress_chunk(stream, chunk),
             {:ok, spool} <- feed_encoded(spool, out) do
          encode_from(fd, stream, spool)
        else
          failed -> encode_failed(failed, stream, spool)
        end

      :eof ->
        finish_encoded(stream, spool)

      {:error, reason} ->
        encode_failed({:read, reason}, stream, spool)
    end
  end

  defp compress_chunk(stream, chunk) do
    case Compression.streaming_compress_chunk(stream, chunk) do
      {:ok, out, stream} -> {:ok, out, stream}
      {:error, reason} -> {:compress, reason}
    end
  end

  # `BodySpool.feed/2` gives a spool that failed up itself: its file and
  # claim are gone.
  defp feed_encoded(spool, out) do
    case BodySpool.feed(spool, out) do
      {:ok, spool} -> {:ok, spool}
      {:error, cause, _recovered} -> {:spool, cause}
    end
  end

  defp finish_encoded(stream, spool) do
    with {:ok, out} <- finish_compress(stream),
         {:ok, spool} <- feed_encoded(spool, out) do
      case BodySpool.to_body(spool) do
        {:ok, encoded} ->
          {:ok, encoded}

        {:error, :spool_failed} ->
          Logger.error("The spool for a body compressed again could not be closed")
          BodySpool.discard(spool)
          {:unheld, Unheld.spool(:spool_failed)}
      end
    else
      failed -> encode_failed(failed, stream, spool)
    end
  end

  defp finish_compress(stream) do
    case Compression.streaming_compress_finish(stream) do
      {:ok, out} -> {:ok, out}
      {:error, reason} -> {:compress, reason}
    end
  end

  # The compressor logged its failure; a spool that failed was given up
  # by `feed/2`. The compressor is given up either way.
  defp encode_failed({:compress, reason}, stream, spool) do
    Compression.streaming_compress_abort(stream)
    BodySpool.discard(spool)
    {:skip, "body cannot be encoded again (#{inspect(reason)})"}
  end

  defp encode_failed({:read, reason}, stream, spool) do
    Compression.streaming_compress_abort(stream)
    BodySpool.discard(spool)
    Logger.error("A body to compress again could not be read: #{inspect(reason)}")
    {:unheld, Unheld.spool_failed()}
  end

  defp encode_failed({:spool, cause}, stream, _spool) do
    Compression.streaming_compress_abort(stream)
    Logger.warning("A body compressed again could not be written to its spool: #{cause}")
    {:unheld, Unheld.spool(cause)}
  end
end
