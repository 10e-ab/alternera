# Load test configuration
# This file is loaded via Code.require_file from the main load_test.exs
# (AFTER Mix.install, so Mint/Jason are available here).

defmodule LoadTest.Setup do
  @moduledoc """
  Configuration and identity plumbing for load testing.

  Two identity modes (FR-051/FR-054, feature 027), selected via TEST_AUTH_MODE:

    * `:ip` (default) — source-IP identity: every proxy-bound (and direct)
      connection binds to 127.0.0.4 so the proxy attributes traffic to the
      Load Test tenant by source IP.
    * `:basic` (TEST_AUTH_MODE=basic) — portable identity: no source binding
      at all. At startup `provision!/0` mints a basic-auth ProxyUser via the
      test-mode API and every proxy-bound request/CONNECT carries a
      `proxy-authorization` header. Credentials live only in memory
      (:persistent_term), never on disk (FR-055).

  The actual tenant/user setup is done via the test-mode API by
  run_load_test.sh because it requires the Phoenix application context.
  """

  @tenant_name "Load Test"
  @proxy_user_display_name "Load Test User"
  @load_test_ip "127.0.0.4"
  @load_test_ip_tuple {127, 0, 0, 4}
  @credentials_key {:load_test_setup, :proxy_credentials}
  # setup.exs lives at load_test/support/ — project root is two levels up.
  @project_root Path.expand("../..", __DIR__)

  def tenant_name, do: @tenant_name
  def proxy_user_display_name, do: @proxy_user_display_name
  def load_test_ip, do: @load_test_ip

  @doc "Identity mode for this run: :basic when TEST_AUTH_MODE=basic, else :ip."
  def auth_mode do
    case System.get_env("TEST_AUTH_MODE") do
      "basic" -> :basic
      _ -> :ip
    end
  end

  @doc """
  Source-IP identity bind tuple. In basic-auth identity mode there is no
  source-IP identity, so this returns nil — callers building socket options
  must use `bind_opts/0` (which omits the bind entirely).
  """
  def load_test_ip_tuple do
    case auth_mode() do
      :basic -> nil
      :ip -> @load_test_ip_tuple
    end
  end

  @doc "Socket bind options: `[ip: {127,0,0,4}]` in ip mode, `[]` in basic mode."
  def bind_opts do
    case load_test_ip_tuple() do
      nil -> []
      tuple -> [ip: tuple]
    end
  end

  @doc """
  Proxy auth headers for proxy-bound requests/CONNECTs:
  `[{"proxy-authorization", "Basic ..."}]` in basic mode, `[]` in ip mode.
  """
  def proxy_auth_headers do
    case auth_mode() do
      :ip ->
        []

      :basic ->
        case :persistent_term.get(@credentials_key, nil) do
          {_username, _password, header_value} ->
            [{"proxy-authorization", header_value}]

          nil ->
            raise "basic-auth identity mode: no minted credentials — " <>
                    "LoadTest.Setup.provision!/0 must run before any proxy traffic"
        end
    end
  end

  @doc ~S"""
  Raw header line for hand-written CONNECT heads:
  `"proxy-authorization: Basic ...\r\n"` in basic mode, `""` in ip mode.
  """
  def proxy_auth_line do
    case proxy_auth_headers() do
      [] -> ""
      [{name, value}] -> "#{name}: #{value}\r\n"
    end
  end

  @doc """
  In basic mode, mints a fresh basic-auth proxy identity for the Load Test
  tenant via `POST /api/test/tenants/:id/test-identities` and stores the
  credentials in :persistent_term (memory only — FR-055). No-op in ip mode.
  Raises with a clear message on any failure.
  """
  def provision! do
    case auth_mode() do
      :ip ->
        :ok

      :basic ->
        tenant_id = load_test_tenant_id!()
        api_key = test_api_key!()
        url = "#{api_base_url()}/api/test/tenants/#{tenant_id}/test-identities"

        headers = [
          {"authorization", "Bearer #{api_key}"},
          {"content-type", "application/json"}
        ]

        case post_json(url, headers, Jason.encode!(%{count: 1})) do
          {:ok, 200, body} ->
            {username, _password, _header} = creds = parse_identity!(body, url)
            :persistent_term.put(@credentials_key, creds)
            IO.puts("✓ Basic-auth identity mode: minted proxy credentials (user: #{username})")
            :ok

          {:ok, status, body} ->
            raise "Failed to mint test identity: HTTP #{status} from #{url}: #{body}"

          {:error, reason} ->
            raise "Failed to mint test identity: could not complete POST #{url}: #{inspect(reason)}"
        end
    end
  end

  defp load_test_tenant_id! do
    case System.get_env("LOAD_TEST_TENANT_ID") do
      id when is_binary(id) and id != "" ->
        id

      _ ->
        raise "basic-auth identity mode requires LOAD_TEST_TENANT_ID to be set " <>
                "(the Load Test tenant UUID)"
    end
  end

  # Mirrors run_load_test.sh: TEST_API_KEY env var, falling back to the
  # .load_test_api_key file in the project root (the shell script does not
  # export the file-sourced key to this process).
  defp test_api_key! do
    case System.get_env("TEST_API_KEY") do
      key when is_binary(key) and key != "" ->
        String.trim(key)

      _ ->
        key_file = Path.join(@project_root, ".load_test_api_key")

        case File.read(key_file) do
          {:ok, contents} ->
            case String.trim(contents) do
              "" -> raise "basic-auth identity mode: #{key_file} is empty and TEST_API_KEY unset"
              key -> key
            end

          {:error, reason} ->
            raise "basic-auth identity mode requires TEST_API_KEY (env var unset and " <>
                    "#{key_file} unreadable: #{inspect(reason)})"
        end
    end
  end

  defp api_base_url do
    case System.get_env("API_BASE_URL") do
      url when is_binary(url) and url != "" ->
        String.trim_trailing(url, "/")

      _ ->
        host = System.get_env("PHOENIX_HOST", "127.0.0.1")
        port = System.get_env("PHOENIX_PORT", "4000")
        "http://#{host}:#{port}"
    end
  end

  defp parse_identity!(body, url) do
    json = Jason.decode!(body)
    identities = json["identities"] || get_in(json, ["data", "identities"])

    case identities do
      [%{"username" => username, "password" => password} | _]
      when is_binary(username) and is_binary(password) ->
        header_value = "Basic " <> Base.encode64("#{username}:#{password}")
        {username, password, header_value}

      _ ->
        raise "Unexpected test-identities response shape from #{url}: #{body}"
    end
  end

  # Minimal synchronous POST using Mint (available post-Mix.install).
  defp post_json(url, headers, body) do
    uri = URI.parse(url)
    scheme = if uri.scheme == "https", do: :https, else: :http
    path = (uri.path || "/") <> if(uri.query, do: "?#{uri.query}", else: "")

    connect_opts =
      if scheme == :https,
        do: [mode: :passive, transport_opts: [verify: :verify_none]],
        else: [mode: :passive]

    case Mint.HTTP.connect(scheme, uri.host, uri.port, connect_opts) do
      {:ok, conn} ->
        case Mint.HTTP.request(conn, "POST", path, headers, body) do
          {:ok, conn, ref} ->
            recv_response(conn, ref, nil, [])

          {:error, conn, reason} ->
            Mint.HTTP.close(conn)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recv_response(conn, ref, status, body_acc) do
    case Mint.HTTP.recv(conn, 0, 15_000) do
      {:ok, conn, responses} ->
        {status, body_acc, done?} =
          Enum.reduce(responses, {status, body_acc, false}, fn
            {:status, ^ref, code}, {_status, acc, done?} -> {code, acc, done?}
            {:data, ^ref, data}, {status, acc, done?} -> {status, [acc | data], done?}
            {:done, ^ref}, {status, acc, _done?} -> {status, acc, true}
            _other, acc -> acc
          end)

        if done? do
          Mint.HTTP.close(conn)
          {:ok, status, IO.iodata_to_binary(body_acc)}
        else
          recv_response(conn, ref, status, body_acc)
        end

      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end
end
