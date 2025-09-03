defmodule ReactiveProxyWeb.CertificateController do
  use ReactiveProxyWeb, :controller

  def download(conn, _params) do
    # Path to the CA certificate from configuration
    ca_cert_file =
      Application.get_env(:reactive_proxy, :storage_paths, [])[:ca_cert_file] ||
        "priv/ssl/ca-cert.pem"

    # Convert relative path to absolute if needed
    cert_path =
      if Path.type(ca_cert_file) == :relative do
        Path.join(:code.priv_dir(:reactive_proxy), Path.relative_to(ca_cert_file, "priv"))
      else
        ca_cert_file
      end

    # Check if the certificate file exists
    if File.exists?(cert_path) do
      # Send the certificate as a download with a user-friendly filename
      send_download(conn, {:file, cert_path},
        filename: "ReactiveProxy-CA.pem",
        content_type: "application/x-pem-file",
        disposition: :attachment
      )
    else
      conn
      |> put_status(:not_found)
      |> put_flash(:error, "Certificate file not found")
      |> redirect(to: ~p"/settings")
    end
  end
end
