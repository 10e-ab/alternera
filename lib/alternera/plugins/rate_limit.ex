defmodule Alternera.Plugins.RateLimit do
  @moduledoc """
  Refuses a request at once when its key is over a rate: `requests` per
  `per_seconds` with `burst` at once, counted per key by
  `Proxy.ClientLimits.Rate`, the counter a usage plan's rate uses.

      %{"id" => "per-client", "plugin" => "rate_limit",
        "settings" => %{"requests" => 10, "per_seconds" => 1, "burst" => 20,
                        "key" => "${client.ref}"}}

  `key` is a plain template (`${client.ref}` by default; `${client_ip}`,
  `${path}`, `${var.<name>}` for a header a Set step read, a plain tenant
  variable), resolved per request; a key that resolves empty is one key
  that every such request shares, so clients with no client reference (the
  anonymous ones) are still counted, together. The counter's bucket is the step's
  own, `step:<pipeline_id>/<step_id>`, so two steps never share counts,
  and a usage plan's counts are apart from every step's.

  Over the rate the step refuses `rate_limited` (`refuses:`), status 429,
  and the answer's `Retry-After` says when the key may pass again: with
  `on_refusal` `fail` (the default) the step fails, and a try's catch or
  On error may answer otherwise; with `skip_to_after` it answers the
  refusal at once, early, as a Respond step in Before does (it has no
  Close for After to run from below). A dry run, a preview and a pipeline test count nothing
  and pass (`previews: :skip`).

  It is written as `call/3` and counts through `Plugin.Provisional.Rate`,
  which the proxy answers with `Proxy.ClientLimits.Rate`. The rate is
  counted per node.
  """

  use Alternera.Plugin,
    id: "rate_limit",
    docs: "rate_limit/docs/user.md",
    name: "Rate limit",
    description:
      "Refuses a request at once (429, Retry-After) when its key, the client by default, is over a rate of requests per period.",
    refuses: %{"rate_limited" => 429},
    previews: :skip,
    exchange: true,
    settings: :cast,
    inline: true

  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Provisional.Rate

  @default_key "${client.ref}"
  @max_key_bytes 256
  @max_requests 1_000_000
  @max_per_seconds 3_600

  # `requests` and `per_seconds` are required, but a Configuration step may
  # fill them: the runner fails the step `not_configured` when they are
  # still empty.
  @impl true
  def settings_opts(%{values: values}) do
    requests = values["requests"]
    # The cast leaves an empty key out; checked here too, so the default's
    # template is never placed at the settings' `key`.
    own_key? = values["key"] not in [nil, ""]
    key = if own_key?, do: values["key"], else: @default_key

    {:ok,
     %{
       rate: %{
         requests: requests,
         per_seconds: values["per_seconds"],
         burst: values["burst"] || requests
       },
       key: key,
       # Where its template is in the signature: the settings', or the
       # default's (`signature/2`).
       key_at: if(own_key?, do: ["key"], else: [])
     }}
  end

  @impl true
  def sides, do: [:request]

  # The key is a plain template (never a secret): the one the settings
  # hold, or, for none or an empty one, the default, which the schema
  # cannot say. It comes from no setting, so its `at` is `[]`.
  @impl true
  def signature(settings, derived) do
    case is_map(settings) && Map.get(settings, "key") do
      key when is_binary(key) and key != "" ->
        derived

      _none ->
        default = %{text: @default_key, at: [], secrecy: :plain, label: nil}
        %{derived | templates: derived.templates ++ [default]}
    end
  end

  # A dry run, a preview and a pipeline test count nothing and pass
  # (`previews: :skip`): `call/3` runs on traffic only.
  @impl true
  def call(inputs, opts, context) do
    key = Inputs.resolve(inputs, opts.key_at)

    case Rate.check(context, key, opts.rate) do
      :ok ->
        {:ok, []}

      {:refuse, retry_ms} ->
        # Retry-After is whole seconds; the refusal says when, rounded up.
        {:refuse, "rate_limited", "over the rate of #{describe_rate(opts.rate)}",
         max(div(retry_ms + 999, 1000), 1) * 1000}
    end
  end

  @impl true
  def editor, do: {:builtin, :rate_limit}

  @impl true
  def settings_schema do
    [
      %{
        key: "requests",
        type: :integer,
        required: true,
        range: {1, @max_requests},
        description: "How many requests one key may send per `per_seconds`."
      },
      %{
        key: "per_seconds",
        type: :integer,
        required: true,
        range: {1, @max_per_seconds},
        description: "The rate's period in seconds."
      },
      %{
        key: "burst",
        type: :integer,
        required: false,
        range: {1, @max_requests},
        description: "How many may pass at once after a quiet spell; `requests` when left out."
      },
      %{
        key: "key",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "key",
        required: false,
        max_length: @max_key_bytes,
        description:
          "What is counted apart, a template (`${client.ref}` by default, `${client_ip}`, `${var.<name>}`; never a secret), at most #{@max_key_bytes} bytes. A key that resolves empty is one key shared by every such request."
      }
    ]
  end

  @impl true
  # The settings as stored carry `on_refusal`, which the SDK takes off
  # before `init/1` sees them (`Plugin.CallAdapter.pop_on_refusal/1`).
  def describe(settings) when is_map(settings) do
    {_on_refusal, settings} = CallAdapter.pop_on_refusal(settings)

    case init(settings) do
      {:ok, %{rate: %{requests: nil, per_seconds: nil}, key: key}} ->
        "Rate limit per #{key}, the rate from Configuration"

      {:ok, %{rate: %{requests: nil, per_seconds: s}, key: key}} ->
        "Rate limit per #{s} s per #{key}, the requests from Configuration"

      {:ok, %{rate: %{requests: n, per_seconds: nil}, key: key}} ->
        "Rate limit: #{n} requests per #{key}, the period from Configuration"

      {:ok, %{rate: rate, key: key}} ->
        "Rate limit: #{describe_rate(rate)} per #{key}"

      {:error, _errors} ->
        "Rate limit"
    end
  end

  def describe(_settings), do: "Rate limit"

  # A rate left to a Configuration step (`configurable_fields/0`) reads as
  # such above, rather than "per s".
  defp describe_rate(%{requests: n, per_seconds: s, burst: b}) do
    base = "#{n} per #{s} s"
    if b == n, do: base, else: base <> ", burst #{b}"
  end
end
