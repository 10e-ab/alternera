defmodule Alternera.Proxy.Interceptors.TestHook do
  @moduledoc """
  What the proxy asks of mocks, spies and auth profiles
  (`Proxy.Interceptors`).

  A behaviour, and the module the proxy calls: each function hands on to the
  registered implementation, but for three that are plain data and run on
  every request, answered here: `unavailable/1`, `cap_bytes/1` and
  `control_header_key?/1`.
  """

  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ControlHeaders
  alias Alternera.Settings

  @control_prefix ControlHeaders.prefix()
  @control_prefix_size byte_size(@control_prefix)
  @own_headers ControlHeaders.own()
  # The prefix's first byte in both cases, taken from the prefix itself so a
  # rename of the prefix cannot leave this check behind.
  @control_first_bytes [
    :binary.first(@control_prefix),
    :binary.first(String.upcase(@control_prefix))
  ]

  # Matching and answering.
  @callback decide(map(), binary() | nil, boolean()) :: term()
  @callback skip_matching?(map() | nil, binary()) :: boolean()
  @callback find_match_measured(map(), binary() | nil) :: {term(), non_neg_integer(), atom()}
  @callback execute(map(), binary() | nil) :: term()
  @callback execute_timed(map(), binary() | nil) :: {term(), non_neg_integer(), atom()}
  @callback execute_matched(map(), term(), map(), binary() | nil, non_neg_integer()) :: term()
  @callback find_switched_mock(map(), binary() | nil) :: {term(), non_neg_integer()}
  @callback switched_mocks?(binary() | nil) :: boolean()
  @callback reads_request_body?(map()) :: boolean()
  @callback mock_waits?(map()) :: boolean()
  @callback create_response(map()) :: struct()

  # A test id on the CONNECT line.
  @callback check_test_header(term()) :: term()
  @callback get_test_response(term(), binary() | nil, map()) :: term()
  @callback create_error_response(integer(), String.t(), term()) :: struct()

  # Creating mocks from traffic.
  @callback mutation?(term(), map() | nil, map() | nil, binary() | nil) :: boolean()
  @callback dispatch(term(), term(), binary() | nil, term(), map() | nil, map() | nil, keyword()) ::
              term()

  # Spies.
  @callback watching_spy(map(), binary() | nil) :: map() | nil
  @callback evaluate_assertions_post_response(
              map(),
              map(),
              map(),
              non_neg_integer(),
              binary() | nil,
              keyword()
            ) :: tuple()
  @callback carries_credentials?(term()) :: boolean()
  @callback format_crash(Exception.t(), Exception.stacktrace(), boolean()) :: String.t()
  @callback redact_assertion_results(term()) :: term()

  # The recording.
  @callback match_context_map(term()) :: map()
  @callback redact_execution(map()) :: map()
  @callback execution_record(map()) :: map()
  @callback create_execution(map()) :: {:ok, term()} | {:error, term()}
  @callback broadcast_execution(map(), term(), binary() | nil) :: term()

  # Auth profiles.
  @callback match_auth_profile(binary() | nil, String.t() | nil) :: term()
  @callback authorize(term(), binary() | nil, struct(), term(), keyword()) :: term()
  # The client id and secret of tenant's auth profile, for the proxy's own
  # Basic credential at an introspection endpoint (`Proxy.IntrospectionCache`).
  @callback client_credentials(binary(), binary()) ::
              {:ok, %{name: String.t(), client_id: String.t(), client_secret: String.t()}}
              | {:error, String.t()}

  # Reads what a tenant's requests look up first into this node's caches, for
  # it and each of its environments (`{id, source}`): `SignInCopy.Loader`.
  @callback warm(binary(), [{String.t(), String.t()}]) :: :ok

  # Drops what those caches hold of a tenant, to be read again.
  @callback forget(binary()) :: :ok

  # What runs under the proxy's supervisors, at the place each list is asked for.
  @callback runtime_children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  @callback service_children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  @callback recording_children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  @callback recording_buffer() :: {atom(), module(), atom()}

  @compile {:inline, impl: 0}
  defp impl, do: :persistent_term.get(__MODULE__)

  @doc "Registers the implementation (`Proxy.Interceptors.load!/0`)."
  @spec register(module()) :: :ok
  def register(module), do: :persistent_term.put(__MODULE__, module)

  @doc "Reads the tests and variables of a tenant and its environments into this node's caches."
  @spec warm(binary(), [{String.t(), String.t()}]) :: :ok
  def warm(tenant_id, environments), do: impl().warm(tenant_id, environments)

  @doc "Drops the tests and variables of a tenant from this node's caches."
  @spec forget(binary()) :: :ok
  def forget(tenant_id), do: impl().forget(tenant_id)

  @doc "Marks a request whose body was not read: body conditions do not match."
  @spec unavailable(map()) :: map()
  def unavailable(request) when is_map(request), do: Map.put(request, :body_match, :unavailable)

  @doc "The largest request body read before matching, in bytes."
  @spec cap_bytes(binary() | nil) :: pos_integer()
  def cap_bytes(tenant_id), do: Settings.get_body_match_max_bytes(tenant_id)

  @doc false
  # `key` is a control header (`ControlHeaders.control?/1`): it starts with
  # `alternera-`, in any case, and is not one of the proxy's own headers
  # under that prefix (the depth header among them, which the H2 door's
  # recorded list still holds, where it would otherwise turn into a label).
  # Runs on every request header: the first-byte guard turns most names away
  # at once, and `HeaderUtils.lower?/2` compares without a downcased copy.
  @spec control_header_key?(term()) :: boolean()
  def control_header_key?(<<first, _::binary>> = key)
      when first in @control_first_bytes and byte_size(key) >= @control_prefix_size do
    HeaderUtils.lower?(binary_part(key, 0, @control_prefix_size), @control_prefix) and
      not HeaderUtils.lower_in?(key, @own_headers)
  end

  def control_header_key?(_key), do: false

  def decide(request, tenant_id, body?), do: impl().decide(request, tenant_id, body?)

  @doc """
  Whether matching is skipped for a request of the client `auth_info` names:
  no mock or spy of the tenant can match it, whatever the request. The codec
  then neither builds the request the matcher reads nor asks it.

  Ask once per request, and only to act on the answer: a true one is the
  request's miss, and emits the matching event the matcher would have.
  """
  @spec skip_matching?(map() | nil, binary()) :: boolean()
  def skip_matching?(auth_info, tenant_id), do: impl().skip_matching?(auth_info, tenant_id)

  def find_match_measured(request, tenant_id), do: impl().find_match_measured(request, tenant_id)
  def execute(request, tenant_id), do: impl().execute(request, tenant_id)
  def execute_timed(request, tenant_id), do: impl().execute_timed(request, tenant_id)

  def execute_matched(test, match_info, request, tenant_id, lookup_us),
    do: impl().execute_matched(test, match_info, request, tenant_id, lookup_us)

  def find_switched_mock(request, tenant_id), do: impl().find_switched_mock(request, tenant_id)
  def switched_mocks?(tenant_id), do: impl().switched_mocks?(tenant_id)
  def reads_request_body?(test), do: impl().reads_request_body?(test)
  def mock_waits?(test), do: impl().mock_waits?(test)
  def create_response(test_response), do: impl().create_response(test_response)

  def check_test_header(headers), do: impl().check_test_header(headers)

  def get_test_response(test_id, tenant_id, request),
    do: impl().get_test_response(test_id, tenant_id, request)

  def create_error_response(status_code, message, test_id),
    do: impl().create_error_response(status_code, message, test_id)

  # A simulated request makes and changes no test (`Proxy.Simulated`).
  def mutation?(_headers, _reverse, %{simulation: %{}}, _tenant_id), do: false

  def mutation?(headers, reverse, auth_info, tenant_id),
    do: impl().mutation?(headers, reverse, auth_info, tenant_id)

  def dispatch(view, headers, tenant_id, request_data, reverse, auth_info, opts \\ []),
    do: impl().dispatch(view, headers, tenant_id, request_data, reverse, auth_info, opts)

  def watching_spy(request, tenant_id), do: impl().watching_spy(request, tenant_id)

  def evaluate_assertions_post_response(test, request, response, time_us, tenant_id, opts),
    do:
      impl().evaluate_assertions_post_response(test, request, response, time_us, tenant_id, opts)

  def carries_credentials?(request), do: impl().carries_credentials?(request)

  def format_crash(exception, stacktrace, credentials?),
    do: impl().format_crash(exception, stacktrace, credentials?)

  def redact_assertion_results(results), do: impl().redact_assertion_results(results)

  def match_context_map(source), do: impl().match_context_map(source)
  def redact_execution(attrs), do: impl().redact_execution(attrs)
  def execution_record(attrs), do: impl().execution_record(attrs)
  def create_execution(attrs), do: impl().create_execution(attrs)

  def broadcast_execution(attrs, execution_id, tenant_id),
    do: impl().broadcast_execution(attrs, execution_id, tenant_id)

  def match_auth_profile(tenant_id, url), do: impl().match_auth_profile(tenant_id, url)

  def authorize(headers, tenant_id, profile, environment_id, opts),
    do: impl().authorize(headers, tenant_id, profile, environment_id, opts)

  def client_credentials(tenant_id, profile_id),
    do: impl().client_credentials(tenant_id, profile_id)

  def runtime_children, do: impl().runtime_children()
  def service_children, do: impl().service_children()
  def recording_children, do: impl().recording_children()
  def recording_buffer, do: impl().recording_buffer()
end
