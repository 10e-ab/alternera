defmodule AlterneraProxy.SSL.MozillaRemovedRoots do
  @moduledoc """
  Reads the roots Mozilla removed from its root store, as the CCADB
  publishes them (Mozilla's "Removed CA Certificates" report, CSV): one row
  per root, with its SHA-256 fingerprint, its name, the NSS and Firefox
  releases that dropped it, and the bug or date of the removal.

  `AlterneraProxy.SSL.TrustStore` matches it against the host's root store
  by fingerprint: a root the host carries that Mozilla removed is flagged
  or turned off. A root Mozilla adds is of no interest here, so the list of
  included roots is not read at all.

  `fetch/0` downloads `source_url/0` (`:trusted_roots_removed_url`). The
  report has no published digest; it is read over HTTPS, refused when it
  holds no row or passes 4 MB, and identified by its SHA-256 so a caller
  can check that what it applies is what it reviewed. A mirror for an
  installation without internet access is set with that key.
  """

  require Logger

  alias AlterneraProxy.SSL.RootCertificate

  @default_source_url "https://ccadb.my.salesforce-sites.com/mozilla/RemovedCACertificateReportCSVFormat"
  @max_bytes 4_000_000
  @fetch_timeout_ms 30_000

  @type root :: %{
          fingerprint_sha256: String.t(),
          label: String.t(),
          organization: String.t() | nil,
          removed_in: String.t() | nil,
          removal_ref: String.t() | nil
        }

  @type t :: %{sha256: String.t(), roots: [root()]}

  @doc "Where `fetch/0` downloads the report from."
  @spec source_url() :: String.t()
  def source_url,
    do: Application.get_env(:alternera_proxy, :trusted_roots_removed_url, @default_source_url)

  @doc "Downloads the report from `source_url/0` and parses it."
  @spec fetch() :: {:ok, t()} | {:error, term()}
  def fetch do
    with {:ok, text} <- download(source_url()) do
      parse(text)
    end
  end

  @doc """
  Parses the report. `{:error, :no_entries}` when it holds no row with a
  fingerprint, `{:error, :unparseable}` when it has no fingerprint column.
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, term()}
  def parse(text) when is_binary(text) do
    case csv_rows(text) do
      [header | rows] ->
        columns = header |> Enum.map(&String.trim/1) |> Enum.with_index() |> Map.new()

        if Map.has_key?(columns, "SHA-256 Fingerprint") do
          rows
          |> Enum.flat_map(&List.wrap(entry(&1, columns)))
          |> Enum.uniq_by(& &1.fingerprint_sha256)
          |> case do
            [] ->
              {:error, :no_entries}

            roots ->
              {:ok,
               %{
                 sha256: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower),
                 roots: roots
               }}
          end
        else
          Logger.error("[MozillaRemovedRoots] the report has no SHA-256 Fingerprint column")
          {:error, :unparseable}
        end

      [] ->
        {:error, :no_entries}
    end
  end

  defp entry(row, columns) do
    field = fn name ->
      case Map.fetch(columns, name) do
        {:ok, index} -> row |> Enum.at(index, "") |> String.trim() |> blank_to_nil()
        :error -> nil
      end
    end

    with fp when is_binary(fp) <- field.("SHA-256 Fingerprint"),
         {:ok, fp} <- RootCertificate.normalize_fingerprint(fp) do
      %{
        fingerprint_sha256: fp,
        label: field.("Root Certificate Name") || "SHA-256 " <> String.slice(fp, 0, 16) <> "…",
        organization: field.("Certificate Issuer Organization") || field.("Owner"),
        removed_in:
          removed_in(field.("NSS Release When Removed"), field.("Firefox Release When Removed")),
        removal_ref: field.("Removal Bug No. or Date")
      }
    else
      _no_fingerprint -> nil
    end
  end

  # Some rows name the release ("NSS 3.94"), some give the bare version
  # ("3.123"); both read "NSS 3.123, Firefox 151".
  defp removed_in(nss, firefox) do
    case Enum.reject([release("NSS", nss), release("Firefox", firefox)], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, ", ")
    end
  end

  defp release(_product, nil), do: nil

  defp release(product, version) do
    if version =~ ~r/\A[0-9]/, do: "#{product} #{version}", else: version
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  # RFC 4180: fields separated by commas, quoted fields may hold commas,
  # line breaks and doubled quotes. Rows end at CRLF or LF.
  defp csv_rows(text), do: csv(text, [], [], [], false)

  defp csv(<<>>, field, row, rows, _quoted) do
    row = [field_text(field) | row]

    rows =
      if row == [""], do: rows, else: [Enum.reverse(row) | rows]

    Enum.reverse(rows)
  end

  defp csv(<<?", ?", rest::binary>>, field, row, rows, true),
    do: csv(rest, [?" | field], row, rows, true)

  defp csv(<<?", rest::binary>>, field, row, rows, true), do: csv(rest, field, row, rows, false)

  defp csv(<<c, rest::binary>>, field, row, rows, true),
    do: csv(rest, [c | field], row, rows, true)

  defp csv(<<?", rest::binary>>, [], row, rows, false), do: csv(rest, [], row, rows, true)

  defp csv(<<?,, rest::binary>>, field, row, rows, false),
    do: csv(rest, [], [field_text(field) | row], rows, false)

  defp csv(<<?\r, ?\n, rest::binary>>, field, row, rows, false),
    do: csv(<<?\n, rest::binary>>, field, row, rows, false)

  defp csv(<<?\n, rest::binary>>, field, row, rows, false) do
    row = Enum.reverse([field_text(field) | row])
    rows = if row == [""], do: rows, else: [row | rows]
    csv(rest, [], [], rows, false)
  end

  defp csv(<<c, rest::binary>>, field, row, rows, false),
    do: csv(rest, [c | field], row, rows, false)

  defp field_text(chars), do: chars |> Enum.reverse() |> IO.iodata_to_binary()

  # The body is collected as it arrives and the download stops once it
  # passes the cap, so a wrong or hostile source cannot fill the memory.
  defp download(url) do
    case Req.get(url,
           receive_timeout: @fetch_timeout_ms,
           retry: false,
           decode_body: false,
           max_redirects: 3,
           into: &collect_capped/2
         ) do
      {:ok, %{status: 200} = response} ->
        if Req.Response.get_private(response, :too_large, false) do
          Logger.error(
            "[MozillaRemovedRoots] #{url} answered with a body larger than #{@max_bytes} bytes"
          )

          {:error, {:too_large, url}}
        else
          {_size, chunks} = Req.Response.get_private(response, :body_chunks, {0, []})
          {:ok, IO.iodata_to_binary(chunks)}
        end

      {:ok, %{status: status}} ->
        Logger.error("[MozillaRemovedRoots] #{url} answered #{status}")
        {:error, {:http_status, status, url}}

      {:error, reason} ->
        Logger.error("[MozillaRemovedRoots] downloading #{url} failed: #{inspect(reason)}")
        {:error, {:download_failed, url, reason}}
    end
  end

  defp collect_capped({:data, data}, {request, response}) do
    {size, chunks} = Req.Response.get_private(response, :body_chunks, {0, []})
    size = size + byte_size(data)

    if size > @max_bytes do
      {:halt, {request, Req.Response.put_private(response, :too_large, true)}}
    else
      {:cont, {request, Req.Response.put_private(response, :body_chunks, {size, [chunks, data]})}}
    end
  end
end
