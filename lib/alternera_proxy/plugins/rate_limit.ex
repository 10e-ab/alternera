defmodule AlterneraProxy.Plugins.RateLimit do
  @moduledoc """
  Refuses a request at once when its key is over a rate: `requests` per
  `per_seconds` with `burst` at once, counted per key by
  `Proxy.CallerLimits.Rate`, the counter a usage plan's rate uses.

      %{"id" => "per-caller", "plugin" => "rate_limit",
        "settings" => %{"requests" => 10, "per_seconds" => 1, "burst" => 20,
                        "key" => "${caller.key}"}}

  `key` is a plain template (`${caller.key}` by default; `${client_ip}`,
  `${path}`, `${var.<name>}` for a header a Set step read, a plain tenant
  variable), resolved per request; a key that resolves empty is one key
  that every such request shares, so callers with no caller key (the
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
  which the proxy answers with `Proxy.CallerLimits.Rate`. The rate is
  counted per node.
  """

  use AlterneraProxy.Plugin,
    id: "rate_limit",
    docs: "rate_limit/docs/user.md",
    name: "Rate limit",
    description:
      "Refuses a request at once (429, Retry-After) when its key, the caller by default, is over a rate of requests per period.",
    feature: nil,
    refuses: %{"rate_limited" => 429},
    previews: :skip,
    exchange: true

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Provisional.Rate

  @keys ~w(requests per_seconds burst key)
  @default_key "${caller.key}"
  @max_key_bytes 256
  @max_requests 1_000_000
  @max_per_seconds 3_600

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known_keys(settings),
         # Required, but a Configuration step may fill them: the runner
         # fails the step `not_configured` when they are still empty.
         {:ok, requests} <- integer(settings, "requests", 1, @max_requests, false),
         {:ok, per_seconds} <- integer(settings, "per_seconds", 1, @max_per_seconds, false),
         {:ok, burst} <- integer(settings, "burst", 1, @max_requests, false),
         {:ok, key} <- key(Map.get(settings, "key")) do
      {:ok,
       %{
         rate: %{requests: requests, per_seconds: per_seconds, burst: burst || requests},
         key: key,
         # Where its template is in the signature: the settings', or the
         # default's (`signature/2`).
         key_at: if(key == Map.get(settings, "key"), do: ["key"], else: [])
       }}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Rate limit settings must be an object"]}

  defp known_keys(settings) do
    case Map.keys(settings) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Rate limit setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp integer(settings, name, min, max, required?) do
    case Map.get(settings, name) do
      nil when required? -> {:error, "#{name} is required"}
      nil -> {:ok, nil}
      "" when not required? -> {:ok, nil}
      value when is_integer(value) and value >= min and value <= max -> {:ok, value}
      value when is_binary(value) -> parse(name, value, min, max)
      _value -> {:error, "#{name} must be a whole number from #{min} to #{max}"}
    end
  end

  defp parse(name, value, min, max) do
    case Integer.parse(String.trim(value)) do
      {number, ""} when number >= min and number <= max -> {:ok, number}
      _ -> {:error, "#{name} must be a whole number from #{min} to #{max}"}
    end
  end

  defp key(nil), do: {:ok, @default_key}
  defp key(""), do: {:ok, @default_key}
  defp key(key) when is_binary(key) and byte_size(key) <= @max_key_bytes, do: {:ok, key}
  defp key(key) when is_binary(key), do: {:error, "the key is over #{@max_key_bytes} bytes"}
  defp key(_key), do: {:error, "the key must be text"}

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
        description:
          "What is counted apart, a template (`${caller.key}` by default, `${client_ip}`, `${var.<name>}`; never a secret), at most #{@max_key_bytes} bytes. A key that resolves empty is one key shared by every such request."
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
