defmodule Alternera.Testing.ProxyHook do
  @moduledoc """
  Mocks, spies and auth profiles as the proxy sees them
  (`Proxy.Interceptors.TestHook`).

  Hands each callback to the module that does the work.

  While the tenant's Tests feature is off (`Alternera.TenantFeatures`)
  this hook finds no mock and no spy and creates none, so a request goes on
  as if the tenant had no tests; a mock named by id on a CONNECT line
  answers as a disabled one. The auth profiles, which pipelines use too,
  keep working.
  """

  @behaviour Alternera.Proxy.Interceptors.TestHook

  require Logger

  alias Alternera.KeptReads
  alias Alternera.Proxy.SignInCopy
  alias Alternera.TenantFeatures
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.AuthTokenCache
  alias Alternera.Testing.AutoMockDispatch
  alias Alternera.Testing.BodyMatch
  alias Alternera.Testing.ExecutionRedaction
  alias Alternera.Testing.MockScript
  alias Alternera.Testing.TestExecutionBuffer
  alias Alternera.Testing.TestExecutionRecorder
  alias Alternera.Testing.TestExecutor
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestsRuntime
  alias Alternera.Testing.TestsStorage
  alias Alternera.Testing.VariableSubstitutor

  @no_match {{:error, :no_match}, 0, :no_host_tests}

  @impl true
  def forget(tenant_id) do
    VariableSubstitutor.invalidate_cache(tenant_id)
    TestMatcher.invalidate_for_tenant(tenant_id)
    TestsStorage.invalidate_cache(tenant_id)
    AuthHostMatcher.invalidate_all()
    :ok
  end

  @impl true
  def warm(tenant_id, environments) do
    unless off?(tenant_id) do
      TestMatcher.warm(tenant_id)
      TestsRuntime.warm(tenant_id)
    end

    environments = [nil | Enum.map(environments, &elem(&1, 0))]
    Enum.each(environments, &VariableSubstitutor.load_variables(tenant_id, &1))
    KeptReads.retain(:variables, tenant_id, Enum.map(environments, &[&1]))
    AuthHostMatcher.warm(tenant_id)
  end

  @impl true
  def decide(request, tenant_id, body?) do
    if off?(tenant_id) do
      {result, lookup_us, mode} = @no_match
      request = if body?, do: BodyMatch.unavailable(request), else: request
      {:head, request, result, lookup_us, mode}
    else
      BodyMatch.decide(request, tenant_id, body?)
    end
  end

  @impl true
  def skip_matching?(auth_info, tenant_id) do
    cond do
      # As `decide/3`: a tenant with the feature off reports no matching.
      off?(tenant_id) ->
        true

      TestMatcher.no_tests?(auth_info, tenant_id) ->
        TestExecutor.emit_no_tests(tenant_id)
        true

      true ->
        false
    end
  rescue
    # The matcher is asked instead, whose own failure the codec handles.
    error ->
      Logger.warning(
        "[Testing.ProxyHook] could not tell whether tenant #{tenant_id} has tests: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      false
  end

  @impl true
  def find_match_measured(request, tenant_id) do
    if off?(tenant_id),
      do: @no_match,
      else: TestExecutor.find_match_measured(request, tenant_id)
  end

  @impl true
  def execute(request, tenant_id) do
    if off?(tenant_id),
      do: {:error, :no_match},
      else: TestExecutor.execute(request, tenant_id)
  end

  @impl true
  def execute_timed(request, tenant_id) do
    if off?(tenant_id), do: @no_match, else: TestExecutor.execute_timed(request, tenant_id)
  end

  @impl true
  defdelegate execute_matched(test, match_info, request, tenant_id, lookup_us), to: TestExecutor
  @impl true
  def find_switched_mock(request, tenant_id) do
    if off?(tenant_id),
      do: {{:error, :no_match}, 0},
      else: TestExecutor.find_switched_mock(request, tenant_id)
  end

  @impl true
  defdelegate mock_waits?(test), to: TestExecutor
  @impl true
  def switched_mocks?(tenant_id),
    do: not off?(tenant_id) and TestMatcher.switched_mocks?(tenant_id)

  @impl true
  defdelegate reads_request_body?(test), to: MockScript
  @impl true
  defdelegate create_response(test_response), to: TestExecutor

  @impl true
  defdelegate check_test_header(headers), to: TestMatcher
  @impl true
  def get_test_response(test_id, tenant_id, request) do
    if off?(tenant_id),
      do: {:error, :test_disabled},
      else: TestExecutor.get_test_response(test_id, tenant_id, request)
  end

  @impl true
  defdelegate create_error_response(status_code, message, test_id), to: TestExecutor

  @impl true
  def mutation?(headers, reverse, auth_info, tenant_id),
    do: AutoMockDispatch.mutation?(headers, reverse, auth_info, tenant_id) and not off?(tenant_id)

  @impl true
  def dispatch(view, headers, tenant_id, request_data, reverse, auth_info, opts) do
    if off?(tenant_id),
      do: :ok,
      else:
        AutoMockDispatch.dispatch(
          view,
          headers,
          tenant_id,
          request_data,
          reverse,
          auth_info,
          opts
        )
  end

  @impl true
  def watching_spy(request, tenant_id),
    do: if(off?(tenant_id), do: nil, else: TestExecutor.watching_spy(request, tenant_id))

  @impl true
  defdelegate evaluate_assertions_post_response(
                test,
                request,
                response,
                time_us,
                tenant_id,
                opts
              ),
              to: TestExecutor

  @impl true
  defdelegate carries_credentials?(request), to: ExecutionRedaction
  @impl true
  defdelegate format_crash(exception, stacktrace, credentials?), to: ExecutionRedaction
  @impl true
  defdelegate redact_assertion_results(results), to: ExecutionRedaction, as: :assertion_results

  @impl true
  defdelegate match_context_map(source), to: TestExecutor
  @impl true
  defdelegate redact_execution(attrs), to: TestExecutionRecorder, as: :redact
  @impl true
  def execution_record(attrs) do
    {_id, record} = TestExecutionRecorder.build_db_record(attrs)
    record
  end

  @impl true
  defdelegate create_execution(attrs), to: TestExecutionRecorder, as: :create

  @impl true
  def broadcast_execution(attrs, execution_id, tenant_id) do
    attrs
    |> TestExecutionRecorder.build_execution_map(execution_id)
    |> TestExecutor.broadcast_execution_result(tenant_id)
  end

  @impl true
  defdelegate match_auth_profile(tenant_id, url), to: AuthHostMatcher, as: :match_url
  @impl true
  defdelegate authorize(headers, tenant_id, profile, environment_id, opts), to: AuthTokenCache

  # An auth profile that holds no client id or secret is refused by name;
  # the secret never appears in an error.
  @impl true
  def client_credentials(tenant_id, profile_id) do
    from_database = fn ->
      Ash.get(AuthProfile, profile_id,
        tenant: tenant_id,
        authorize?: false,
        not_found_error?: false
      )
    end

    from_copy = fn ->
      profile = SignInCopy.auth_profile(tenant_id, profile_id)
      {:ok, profile && struct(AuthProfile, profile)}
    end

    with {:ok, %AuthProfile{} = profile} <- SignInCopy.read(from_database, from_copy),
         {:ok, secret} when is_binary(secret) and secret != "" <-
           AuthProfile.get_decrypted_client_secret(profile),
         id when is_binary(id) and id != "" <- profile.client_id do
      {:ok, %{name: profile.name, client_id: id, client_secret: secret}}
    else
      {:ok, nil} ->
        {:error, "auth profile #{profile_id} not found"}

      {:error, :decrypt_failed} ->
        {:error, "the auth profile's client secret cannot be decrypted"}

      {:error, error} ->
        Logger.error("Could not read auth profile #{profile_id}: #{inspect(error)}")
        {:error, "the auth profile could not be read"}

      _missing ->
        {:error, "the auth profile has no client id and secret"}
    end
  end

  @impl true
  def runtime_children do
    # Compiled tests runtime manager for hot-code reloading of mocks/spies
    [TestsRuntime]
  end

  @impl true
  def service_children do
    # In-memory single-flight cache of host-bound authorization tokens
    # (025). ETS-in-init + re-acquire-on-restart, so ordering is not
    # load-bearing; kept next to InternalAuth as it serves the same
    # probe/replay executors.
    [AuthTokenCache]
  end

  @impl true
  def recording_children do
    # TestExecutionBuffer is always enabled - batches test execution inserts
    buffer_config = Application.get_env(:alternera, :test_execution_buffer, [])
    [{TestExecutionBuffer, buffer_config}]
  end

  defp off?(tenant_id), do: TenantFeatures.off?(tenant_id, :tests)

  @impl true
  def recording_buffer, do: {:test_execution_buffer, TestExecutionBuffer, :test_execution_buffer}
end
