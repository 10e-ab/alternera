defmodule ReactiveProxy.Testing.TestIdHeader do
  @moduledoc """
  Shared handling of the `REACTIVE-PROXY-TEST-ID` header for mocks and spies
  created from a recorded exchange.

  Both types are addressed by a test id: the identifying routing condition is a
  header equality on `REACTIVE-PROXY-TEST-ID`, and the same header is stored on
  the test's request so the editor shows the request that triggers it.

  When the recorded request already carried the header — under any casing, since
  clients spell it however they like — its value is adopted, so the created test
  matches the traffic it was built from instead of a freshly minted id nobody
  sends. Otherwise an id is generated as a suggestion.
  """

  alias ReactiveProxy.Proxy.HeaderUtils

  @header "REACTIVE-PROXY-TEST-ID"

  @doc "The canonical header name."
  @spec header_name() :: String.t()
  def header_name, do: @header

  @doc "True when `name` is the test-id header, regardless of casing."
  @spec test_id_header?(String.t() | atom()) :: boolean()
  def test_id_header?(name), do: String.downcase(to_string(name)) == String.downcase(@header)

  @doc """
  Returns the test id to use for a test built from `request_headers`.

  Adopts the request's own `REACTIVE-PROXY-TEST-ID` (case-insensitive) and
  generates a UUID when the request carries none or carries a blank one.

  The adopted value is taken verbatim, whitespace and all: it becomes both the
  test's condition value and the header on its stored request, and
  `ConditionEvaluator` compares header values byte-for-byte — trimming one side
  would leave the test unable to match its own recorded request.
  """
  @spec resolve(map() | list() | nil) :: String.t()
  def resolve(request_headers) do
    if adopted?(request_headers) do
      HeaderUtils.get_header_case_insensitive(request_headers, @header)
    else
      Ash.UUID.generate()
    end
  end

  @doc """
  Whether `request_headers` already carry a usable test id.

  True exactly when `resolve/1` would adopt the request's own id rather than
  mint a fresh one, which is the difference between a mock that matches the
  traffic it was built from and one that stays inert until a client starts
  sending the header. The create-from-exchange modal tells the operator which
  of the two they are about to get, so the rule lives here rather than being
  restated there — a second copy could disagree with the id actually resolved.

  ## Examples

      iex> ReactiveProxy.Testing.TestIdHeader.adopted?(%{"reactive-proxy-test-id" => "cart-42"})
      true
      iex> ReactiveProxy.Testing.TestIdHeader.adopted?(%{"REACTIVE-PROXY-TEST-ID" => "   "})
      false
      iex> ReactiveProxy.Testing.TestIdHeader.adopted?(%{"host" => "example.com"})
      false
  """
  @spec adopted?(map() | list() | nil) :: boolean()
  def adopted?(request_headers) do
    case HeaderUtils.get_header_case_insensitive(request_headers, @header) do
      value when is_binary(value) -> String.trim(value) != ""
      _ -> false
    end
  end

  @doc """
  The test id for a test of `type` built from `request_headers`, or `nil` for a
  type that carries none.

  Mocks and spies are addressed by a test id; probes make their own request and
  match nothing, so they get none.
  """
  @spec resolve_for(map() | list() | nil, atom()) :: String.t() | nil
  def resolve_for(request_headers, type) when type in [:mock, :spy],
    do: resolve(request_headers)

  def resolve_for(_request_headers, _type), do: nil

  @doc """
  The routing condition that binds a test to `test_id`.

  `generated: true` stamps the condition as carrying an id the proxy MINTED
  for a request that sent none — a suggestion nobody sends yet — as opposed to
  one adopted from the request. The stamp is recorded here, at the one moment
  the fact is known, because the staleness gate (`RequestIdentity`) reads the
  condition differently for a generated id, and a condition travels with the
  test through export/import where the source exchange and its snapshot do
  not. `ConditionEvaluator` and the compiler ignore the extra key.
  """
  @generated_key "generated"

  @spec condition(String.t(), keyword()) :: map()
  def condition(test_id, opts \\ []) do
    base = %{"type" => "header", "field" => @header, "operator" => "equals", "value" => test_id}

    if Keyword.get(opts, :generated, false),
      do: Map.put(base, @generated_key, true),
      else: base
  end

  @doc "True when `condition` was stamped by `condition/2` as carrying a generated id."
  @spec generated_condition?(map()) :: boolean()
  def generated_condition?(%{@generated_key => true}), do: true
  def generated_condition?(_condition), do: false

  @doc """
  Writes `test_id` into `headers` unless the header already carries it.

  When the id was adopted, the recorded header already holds it and is left
  byte-for-byte alone — these headers are the request the test was built from, so
  rewriting them (even just to recase) would edit the recording. Only a missing,
  blank or disagreeing header is written, and then under the casing the map
  already uses.
  """
  @spec put(map() | nil, String.t()) :: map()
  def put(headers, test_id) do
    headers = headers || %{}

    if HeaderUtils.get_header_case_insensitive(headers, @header) == test_id do
      headers
    else
      HeaderUtils.put_header_case_insensitive(headers, @header, test_id)
    end
  end
end
