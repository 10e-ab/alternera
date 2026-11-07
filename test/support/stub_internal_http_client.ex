defmodule AlterneraProxy.Test.StubInternalHttpClient do
  @moduledoc """
  Test double for `AlterneraProxy.Proxy.InternalHttpClient`.

  Substitutes the proxy dial so unit tests can assert on the *shape* of an
  outgoing request — method, URL, headers, form params — and hand back a canned
  response, without a listener, a tenant, or an `InternalAuth` token.

  The handler is held in a named Agent rather than the process dictionary
  because `AuthTokenCache` performs its refresh inside a task under its own
  GenServer: a process-scoped seam would be invisible from there. That makes
  the stub global, so installing it is only safe in `async: false` modules.

  ## Usage

      setup do
        StubInternalHttpClient.install()
        :ok
      end

      test "sends the grant type" do
        StubInternalHttpClient.stub(fn req ->
          assert req.method == "POST"
          assert StubInternalHttpClient.form_params(req)["grant_type"] == "client_credentials"
          StubInternalHttpClient.json(%{"access_token" => "tok"})
        end)
      end

  The transport itself — that a request actually crosses the proxy over Mint —
  is covered end-to-end by `system_test/probe_host_auth_test.exs`, not here.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `AlterneraProxy.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  @behaviour AlterneraProxy.Proxy.InternalHttpClient

  @store __MODULE__.Store

  @typedoc "The request as seen by the stub."
  @type request :: %{
          method: String.t(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary() | nil,
          opts: keyword()
        }

  @doc """
  Points `InternalHttpClient` at this module and starts the handler store.

  Both are undone when the test exits, so a crashed test cannot leak the stub
  into an unrelated module.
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

    Application.put_env(:alternera_proxy, :internal_http_client, __MODULE__)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:alternera_proxy, :internal_http_client)
    end)

    :ok
  end

  @doc """
  Installs `fun` as the handler for the next request(s).

  `fun` receives a `t:request/0` and returns whatever `request/5` should return
  — typically `json/1`, `json/2`, `text/2`, or an `{:error, reason}` tuple.
  """
  def stub(fun) when is_function(fun, 1) do
    Agent.update(@store, fn _ -> fun end)
  end

  @impl AlterneraProxy.Proxy.InternalHttpClient
  def request(method, url, headers, body, opts) do
    case Agent.get(@store, & &1) do
      nil ->
        raise "#{inspect(__MODULE__)}: no handler installed — call stub/1 before the request"

      fun ->
        fun.(%{method: method, url: url, headers: headers, body: body, opts: opts})
    end
  end

  @doc """
  `stream/7` through the same handler: its `{:ok, %{status:, headers:,
  body:}}` answer is handed to `handle` as one chunk.
  """
  @impl AlterneraProxy.Proxy.InternalHttpClient
  def stream(method, url, headers, body, acc, handle, opts) do
    case request(method, url, headers, body, opts) do
      {:ok, %{status: status, headers: response_headers, body: response_body}} ->
        {:ok, status, response_headers, handle.(status, response_body, acc)}

      {:error, _reason} = error ->
        error
    end
  end

  ## ── helpers for building responses ───────────────────────────────────────

  @doc "A 200 JSON response."
  def json(payload), do: json(200, payload)

  @doc "A JSON response with an explicit status."
  def json(status, payload) do
    {:ok,
     %{
       status: status,
       headers: [{"content-type", "application/json"}],
       body: Jason.encode!(payload)
     }}
  end

  @doc "A plain-text response with an explicit status."
  def text(status, body) do
    {:ok, %{status: status, headers: [{"content-type", "text/plain"}], body: body}}
  end

  ## ── helpers for inspecting the request ───────────────────────────────────

  @doc "Decodes a form-encoded request body into a map of params."
  def form_params(%{body: nil}), do: %{}
  def form_params(%{body: body}), do: URI.decode_query(body)

  @doc "Fetches a request header value by (case-insensitive) name, or nil."
  def header(%{headers: headers}, name) do
    wanted = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == wanted, do: value
    end)
  end

  @doc "The request URL parsed into a `URI`."
  def uri(%{url: url}), do: URI.parse(url)
end
