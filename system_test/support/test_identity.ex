defmodule AlterneraProxy.SystemTest.TestIdentity do
  @moduledoc """
  Portable proxy-identity abstraction for the system-test suite
  (feature 027, FR-051/053/054 — see specs/027-observatory-compiled-mode/
  identity-inventory.md).

  Three modes, selected by the `TEST_AUTH_MODE` env var:

    * `:ip` (default) — historical behavior: each identity slot is a loopback
      source IP the client binds to (`127.0.0.3` primary / `127.0.0.5`
      secondary), matched by the target's IP-auth proxy users. Requires
      loopback aliases on the client host.

    * `:basic` — portable behavior: at bootstrap the suite self-provisions
      basic-auth credentials via the target's test-mode API
      (`POST /api/test/tenants/:id/test-identities`), keeps them in memory
      only (`:persistent_term`, FR-055), and every proxy-bound request
      carries a `proxy-authorization: Basic …` header instead of a source
      bind. No loopback aliases are needed (FR-054).

    * `:none` — no proxy credentials at all: no source bind, no
      `proxy-authorization` header, nothing minted at bootstrap. For targets
      whose proxy endpoint is fronted by something that authenticates on the
      suite's behalf — notably the companion tunnel, which relays the local
      plaintext port to the secure ingress over mTLS and is the identity as
      far as the proxy is concerned. Like basic mode it needs no loopback
      aliases, and source-IP-auth tests (`requires_ip_auth`) are excluded.

  Client helpers thread these through as *defaults*: in basic mode the
  default source-bind disappears (`client_ip/1` → nil, `bind_opts/1` → [])
  and the default proxy-authorization appears; in none mode both disappear;
  per-test explicit `:from_ip`/`:client_ip`/`:auth` options still win.

  NOTE: h2c prior-knowledge inbound has NO credential path on the wire
  (the proxy authenticates h2c by source IP only), so h2c-inbound tests
  must be tagged `requires_ip_auth` and are excluded in basic mode.
  """

  @primary_tenant_id "b2512db0-3bef-42ec-a13f-02925c297063"
  @secondary_tenant_id "c3623ec1-4cf0-53fd-b24a-13a36d3a8174"

  # Historical ip-mode source binds (see identity-inventory.md "Identity slots")
  @primary_ip {127, 0, 0, 3}
  @secondary_ip {127, 0, 0, 5}

  @doc """
  Identity mode for this run: `:basic` when TEST_AUTH_MODE=basic, `:none`
  when TEST_AUTH_MODE=none, else `:ip`.
  """
  def mode do
    case System.get_env("TEST_AUTH_MODE") do
      "basic" -> :basic
      "none" -> :none
      _ -> :ip
    end
  end

  @doc """
  Provision basic-auth identities for both tenants (no-op in `:ip`/`:none`
  mode — neither has credentials to mint).

  Called from `Bootstrap.start/0` before any test runs. Credentials are
  stored in `:persistent_term` only — never on disk (FR-055). Raises with
  an actionable message on any failure (endpoint missing, bad API key, …).

  The primary slot is mandatory — any minting failure aborts the run.
  The secondary slot is minted best-effort: a key bound to the primary
  tenant can mint for System Test 2 only when its user holds at least
  `test_admin` there (`AlterneraProxyWeb.OperationalApiAccess`) — true for
  the key `setup_tenants.exs` creates, not necessarily for a key an
  operator pasted into an Observatory target. Every dual-tenant test is
  tagged `requires_ip_auth` (excluded in basic mode), so nothing runnable
  consumes the secondary slot today; if a test does ask for it,
  `auth_header(:secondary)` raises the stored minting error.
  """
  def provision! do
    case mode() do
      mode when mode in [:ip, :none] ->
        :ok

      :basic ->
        :persistent_term.put(
          {__MODULE__, :primary},
          mint_identity!(:primary, @primary_tenant_id)
        )

        secondary =
          try do
            mint_identity!(:secondary, @secondary_tenant_id)
          rescue
            e in RuntimeError ->
              require Logger

              Logger.warning(
                "[TestIdentity] secondary-slot minting unavailable (key user not a member of System Test 2?): " <>
                  e.message
              )

              {:unavailable, e.message}
          end

        :persistent_term.put({__MODULE__, :secondary}, secondary)
        :ok
    end
  end

  @doc """
  `\"Basic \" <> Base.encode64(user:pass)` for the slot in basic mode;
  nil in ip/none mode (no proxy-authorization is sent by default).
  """
  def auth_header(slot \\ :primary) do
    case mode() do
      mode when mode in [:ip, :none] ->
        nil

      :basic ->
        {username, password} = credentials!(slot)
        "Basic " <> Base.encode64("#{username}:#{password}")
    end
  end

  @doc "`[{\"proxy-authorization\", …}]` in basic mode; `[]` in ip/none mode."
  def proxy_auth_headers(slot \\ :primary) do
    case auth_header(slot) do
      nil -> []
      value -> [{"proxy-authorization", value}]
    end
  end

  @doc """
  `\"proxy-authorization: …\\r\\n\"` in basic mode; `\"\"` in ip/none mode.
  For tests/helpers that hand-write raw request heads.
  """
  def proxy_auth_line(slot \\ :primary) do
    case auth_header(slot) do
      nil -> ""
      value -> "proxy-authorization: #{value}\r\n"
    end
  end

  @doc """
  The historical source-bind tuple for the slot in ip mode
  (`{127,0,0,3}` primary / `{127,0,0,5}` secondary); nil in basic/none mode.
  """
  def client_ip(slot \\ :primary)
  def client_ip(:primary), do: if(mode() == :ip, do: @primary_ip)
  def client_ip(:secondary), do: if(mode() == :ip, do: @secondary_ip)

  @doc "`[ip: client_ip(slot)]` in ip mode; `[]` in basic/none mode."
  def bind_opts(slot \\ :primary) do
    case client_ip(slot) do
      nil -> []
      ip -> [ip: ip]
    end
  end

  # ── Internals ──────────────────────────────────────────────────────

  defp credentials!(slot) do
    case :persistent_term.get({__MODULE__, slot}, nil) do
      nil ->
        raise "TestIdentity: no minted credentials for slot #{inspect(slot)} — " <>
                "TestIdentity.provision!/0 must run (via Bootstrap.start/0) before tests " <>
                "in basic mode (TEST_AUTH_MODE=basic)"

      {:unavailable, reason} ->
        raise "TestIdentity: slot #{inspect(slot)} has no credentials — minting failed at " <>
                "bootstrap (#{reason}). Tests needing the secondary identity must be " <>
                "tagged :requires_ip_auth (see identity-inventory.md)"

      {_username, _password} = credentials ->
        credentials
    end
  end

  defp mint_identity!(slot, tenant_id) do
    api_key = test_api_key!()
    url = "#{api_base_url()}/api/test/tenants/#{tenant_id}/test-identities"

    request =
      Req.post(url,
        headers: [{"authorization", "Bearer #{api_key}"}],
        json: %{count: 1},
        retry: false,
        receive_timeout: 15_000
      )

    case request do
      {:ok, %{status: status, body: %{"identities" => [%{"username" => u, "password" => p} | _]}}}
      when status in 200..299 and is_binary(u) and is_binary(p) ->
        {u, p}

      {:ok, %{status: 404, body: body}} ->
        raise "TestIdentity: minting endpoint not found (404) at #{url} — the target " <>
                "instance predates FR-050 (POST /api/test/tenants/:id/test-identities). " <>
                "Body: #{inspect(body)}"

      {:ok, %{status: status, body: body}} when status in [401, 403] ->
        raise "TestIdentity: minting rejected (#{status}) for slot #{inspect(slot)} at " <>
                "#{url} — check TEST_API_KEY validity/tenant membership and that the " <>
                "target runs in test mode. Body: #{inspect(body)}"

      {:ok, %{status: status, body: body}} ->
        raise "TestIdentity: unexpected minting response (#{status}) for slot " <>
                "#{inspect(slot)} at #{url}: #{inspect(body)}"

      {:error, error} ->
        raise "TestIdentity: minting request failed for slot #{inspect(slot)} at " <>
                "#{url}: #{inspect(error)}"
    end
  end

  defp api_base_url do
    case System.get_env("API_BASE_URL") do
      nil ->
        host = System.get_env("PHOENIX_HOST", "127.0.0.1")
        port = System.get_env("PHOENIX_PORT", "4000")
        "http://#{host}:#{port}"

      base ->
        String.trim_trailing(base, "/")
    end
  end

  defp test_api_key! do
    case System.get_env("TEST_API_KEY") do
      key when is_binary(key) and key != "" ->
        key

      _ ->
        read_api_key_file!()
    end
  end

  defp read_api_key_file! do
    path = Path.join(File.cwd!(), ".system_test_api_key")

    case File.read(path) do
      {:ok, content} ->
        case String.trim(content) do
          "" ->
            raise "TestIdentity: #{path} is empty — set TEST_API_KEY or regenerate the key file"

          key ->
            key
        end

      {:error, reason} ->
        raise "TestIdentity: basic mode needs an API key to mint identities but " <>
                "TEST_API_KEY is unset and #{path} could not be read (#{inspect(reason)})"
    end
  end
end
