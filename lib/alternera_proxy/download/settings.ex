defmodule AlterneraProxy.Download.Settings do
  @moduledoc """
  Renders the two Maven `settings.xml` documents a download run (037) hands to
  the sidecar: one that resolves straight from Maven Central, one that
  resolves through the proxy.

  The proxied document carries the run's minted basic-auth credential (D3 in
  specs/037-observatory-download-runs/research.md). Two rules follow from
  that and both are pinned by tests:

    * every interpolated value is XML-escaped — a credential is generated, so
      it can contain `&` or `<` and would otherwise produce a document Maven
      refuses with a parse error that looks nothing like an auth problem;
    * with no credential the `<username>`/`<password>` elements are omitted
      entirely, never rendered empty. Maven sends an empty credential as a
      credential, and the proxy would then refuse the run with a 407 that
      reads like a provisioning failure.

  The rendered documents are written under `download_test/tmp/` and are never
  printed: they are the one place a run's credential exists on disk.
  """

  @central "https://repo.maven.apache.org/maven2"

  @doc "Settings for the unproxied baseline resolution."
  @spec direct(Path.t()) :: String.t()
  def direct(repo_path) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <settings xmlns="http://maven.apache.org/SETTINGS/1.0.0"
              xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
              xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.0.0 http://maven.apache.org/xsd/settings-1.0.0.xsd">

      <localRepository>#{escape(repo_path)}</localRepository>

    #{mirrors()}
    </settings>
    """
  end

  @doc """
  Settings for the proxied resolution.

  `credentials` is `{username, password}` for a minted basic-auth identity, or
  `nil` when the run authenticates some other way.
  """
  @spec proxy(Path.t(), String.t(), :inet.port_number(), {String.t(), String.t()} | nil) ::
          String.t()
  def proxy(repo_path, proxy_host, proxy_port, credentials) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <settings xmlns="http://maven.apache.org/SETTINGS/1.0.0"
              xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
              xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.0.0 http://maven.apache.org/xsd/settings-1.0.0.xsd">

      <localRepository>#{escape(repo_path)}</localRepository>

    #{mirrors()}
      <proxies>
        <proxy>
          <id>alternera-proxy</id>
          <active>true</active>
          <protocol>http</protocol>
          <host>#{escape(proxy_host)}</host>
          <port>#{proxy_port}</port>#{credential_elements(credentials)}
        </proxy>
      </proxies>

    </settings>
    """
  end

  defp mirrors do
    """
      <mirrors>
        <mirror>
          <id>central-mirror</id>
          <mirrorOf>*</mirrorOf>
          <url>#{@central}</url>
        </mirror>
      </mirrors>
    """
  end

  defp credential_elements(nil), do: ""

  defp credential_elements({username, password}) do
    """

          <username>#{escape(username)}</username>
          <password>#{escape(password)}</password>\
    """
  end

  defp escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
