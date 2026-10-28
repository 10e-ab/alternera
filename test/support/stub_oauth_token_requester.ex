defmodule AlterneraProxy.Test.StubOAuthTokenRequester do
  @moduledoc """
  Test double for the HTTP call `AlterneraProxy.Email.OAuthToken` makes to a
  configured OAuth2 token endpoint.

  Same pattern, and the same reason, as
  `AlterneraProxy.Test.StubInternalHttpClient`: `OAuthToken` is a named
  singleton GenServer, so its fetch does not run in the calling test's
  process tree and a process-scoped seam (`$callers`) would be invisible to
  it. The handler is held in a named Agent behind a global
  `Application.put_env(:alternera_proxy, :oauth_token_requester, __MODULE__)`,
  which makes installing it only safe in `async: false` modules.

  ## Usage

      setup do
        StubOAuthTokenRequester.install()
        :ok
      end

      test "fetches a token" do
        StubOAuthTokenRequester.stub(fn _url, _params ->
          StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => 300})
        end)
      end
  """

  alias AlterneraProxy.Email.OAuthToken

  @behaviour OAuthToken

  @store __MODULE__.Store

  @doc """
  Points `OAuthToken` at this module and starts the handler store. Both are
  undone on test exit, and the token cache is invalidated on both install
  and exit so no cached token (real or stubbed) from another test leaks in
  either direction.
  """
  def install do
    # Supervised by the test, not linked to it: ExUnit stops the store
    # synchronously before the next test starts. A linked Agent dies
    # asynchronously with its test process, so the next install could see
    # `:already_started` for a store that is gone by the time it is used.
    spec = %{id: @store, start: {Agent, :start_link, [fn -> nil end, [name: @store]]}}

    case ExUnit.Callbacks.start_supervised(spec) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> Agent.update(@store, fn _ -> nil end)
    end

    Application.put_env(:alternera_proxy, :oauth_token_requester, __MODULE__)
    OAuthToken.invalidate()

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:alternera_proxy, :oauth_token_requester)
      OAuthToken.invalidate()
    end)

    :ok
  end

  @doc """
  Installs `fun` as the handler for the next request(s). `fun` receives
  `(url, form_params)` and returns whatever `request/2` should return —
  typically `json/1`, `json/2`, or an `{:error, reason}` tuple.
  """
  def stub(fun) when is_function(fun, 2) do
    Agent.update(@store, fn _ -> fun end)
  end

  @impl OAuthToken
  def request(url, params) do
    case Agent.get(@store, & &1) do
      nil ->
        raise "#{inspect(__MODULE__)}: no handler installed — call stub/1 before the request"

      fun ->
        fun.(url, params)
    end
  end

  @doc "A 200 JSON response."
  def json(payload), do: json(200, payload)

  @doc "A JSON response with an explicit status."
  def json(status, payload), do: {:ok, %{status: status, body: payload}}
end
