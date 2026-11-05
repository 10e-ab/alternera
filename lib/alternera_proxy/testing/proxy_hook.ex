defmodule AlterneraProxy.Testing.ProxyHook do
  @moduledoc """
  Mocks, spies and auth profiles as the proxy sees them
  (`Proxy.Interceptors.TestHook`).

  Hands each callback to the module that does the work.
  """

  @behaviour AlterneraProxy.Proxy.Interceptors.TestHook

  require Logger

  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache
  alias AlterneraProxy.Testing.AutoMockDispatch
  alias AlterneraProxy.Testing.BodyMatch
  alias AlterneraProxy.Testing.ExecutionRedaction
  alias AlterneraProxy.Testing.MockScript
  alias AlterneraProxy.Testing.TestExecutionBuffer
  alias AlterneraProxy.Testing.TestExecutionRecorder
  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.Testing.TestsRuntime

  @impl true
  defdelegate decide(request, tenant_id, body?), to: BodyMatch
  @impl true
  defdelegate find_match_measured(request, tenant_id), to: TestExecutor
  @impl true
  defdelegate execute(request, tenant_id), to: TestExecutor
  @impl true
  defdelegate execute_timed(request, tenant_id), to: TestExecutor
  @impl true
  defdelegate execute_matched(test, match_info, request, tenant_id, lookup_us), to: TestExecutor
  @impl true
  defdelegate find_switched_mock(request, tenant_id), to: TestExecutor
  @impl true
  defdelegate mock_waits?(test), to: TestExecutor
  @impl true
  defdelegate switched_mocks?(tenant_id), to: TestMatcher
  @impl true
  defdelegate reads_request_body?(test), to: MockScript
  @impl true
  defdelegate create_response(test_response), to: TestExecutor

  @impl true
  defdelegate check_test_header(headers), to: TestMatcher
  @impl true
  defdelegate get_test_response(test_id, tenant_id, request), to: TestExecutor
  @impl true
  defdelegate create_error_response(status_code, message, test_id), to: TestExecutor

  @impl true
  defdelegate mutation?(headers, reverse, auth_info, tenant_id), to: AutoMockDispatch
  @impl true
  defdelegate dispatch(view, headers, tenant_id, request_data, reverse, auth_info, opts),
    to: AutoMockDispatch

  @impl true
  defdelegate watching_spy(request, tenant_id), to: TestExecutor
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
    with {:ok, %AuthProfile{} = profile} <-
           Ash.get(AuthProfile, profile_id,
             tenant: tenant_id,
             authorize?: false,
             not_found_error?: false
           ),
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
    buffer_config = Application.get_env(:alternera_proxy, :test_execution_buffer, [])
    [{TestExecutionBuffer, buffer_config}]
  end

  @impl true
  def recording_buffer, do: {:test_execution_buffer, TestExecutionBuffer, :test_execution_buffer}
end
