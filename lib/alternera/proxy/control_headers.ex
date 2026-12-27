defmodule Alternera.Proxy.ControlHeaders do
  @moduledoc """
  The `alternera-*` request headers a client uses to steer the proxy's test
  machinery: `alternera-test-id`, `alternera-test-create` and the rest of
  that family, plus any `alternera-<name>` a client sends to label its
  traffic. A control header becomes an automatic label, a test condition
  when a test is made from the exchange, and is left out of response diffs
  and similarity matching.

  The proxy and its plugins also send headers of their own under the same
  prefix (the call depth, a plugin host's call framing, the assistant's
  traffic mark, a release preview token, the caller identity, a draft token
  and what a draft call ran). Those are
  not control headers: they behave like any other header. Every such
  header is listed in `@own`, so a new one is added here, or it turns into
  a label and a condition that can never hold.
  """

  @prefix "alternera-"

  @own ~w(
    alternera-depth
    alternera-assistant-traffic
    alternera-release-preview
    alternera-client
    alternera-trace
    alternera-host-token
    alternera-inputs
    alternera-headers
    alternera-properties
    alternera-definition
    alternera-deadline-ms
    alternera-answer-headers
    alternera-answer-headers-omitted
    alternera-hops
    alternera-draft
    alternera-ran
  )

  @doc "The prefix every control header starts with, lower case."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc "The proxy's own headers under the prefix, lower case."
  @spec own() :: [String.t()]
  def own, do: @own

  @doc """
  Whether `name` (any case) is a control header: it starts with the prefix
  and is not one of the proxy's own.

      iex> Alternera.Proxy.ControlHeaders.control?("ALTERNERA-TEST-ID")
      true
      iex> Alternera.Proxy.ControlHeaders.control?("alternera-depth")
      false
      iex> Alternera.Proxy.ControlHeaders.control?("accept")
      false
  """
  @spec control?(term()) :: boolean()
  def control?(name) when is_binary(name) or is_atom(name) do
    downcased = Alternera.HeaderUtils.entering_name(to_string(name))
    String.starts_with?(downcased, @prefix) and downcased not in @own
  end

  def control?(_name), do: false
end
