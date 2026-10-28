defmodule AlterneraProxy.Observatory.DownloadReportLookupTest do
  @moduledoc """
  `TestWorker.read_download_report/3` (037) — how a run finds its own report.

  Three things narrow the search and each one prevents a specific wrong
  verdict: the reports directory, the protocol's prefix (the other leg of a
  "both" batch writes into the same directory), and an mtime after the run
  started (an earlier run's report is still sitting there).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Download
  alias AlterneraProxy.Observatory.TestWorker

  setup do
    root = Path.join(System.tmp_dir!(), "download_reports_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Download.reports_dir(root))
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp write_report(root, name, body, mtime_offset_s \\ 0) do
    path = Path.join(Download.reports_dir(root), name)
    File.write!(path, Jason.encode!(body))

    if mtime_offset_s != 0 do
      mtime =
        (System.os_time(:second) + mtime_offset_s)
        |> DateTime.from_unix!()
        |> DateTime.to_naive()
        |> NaiveDateTime.to_erl()

      File.touch!(path, mtime)
    end

    path
  end

  test "reads the report this run just wrote", %{root: root} do
    write_report(root, "download_http1_20260905_201403.json", %{"protocol" => "http1"})

    assert {:ok, %{"protocol" => "http1"}} =
             TestWorker.read_download_report(root, "http1", System.os_time(:second) - 60)
  end

  test "ignores the other protocol's report from the same batch", %{root: root} do
    write_report(root, "download_http2_20260905_201403.json", %{"protocol" => "http2"})

    assert :error =
             TestWorker.read_download_report(root, "http1", System.os_time(:second) - 60)
  end

  test "ignores a report that predates the run", %{root: root} do
    write_report(root, "download_http1_20260901_090000.json", %{"protocol" => "http1"}, -3600)

    assert :error = TestWorker.read_download_report(root, "http1", System.os_time(:second) - 60)
  end

  test "picks the newest when a run wrote more than one", %{root: root} do
    write_report(root, "download_http1_20260905_201403.json", %{"marker" => "older"})
    write_report(root, "download_http1_20260905_202000.json", %{"marker" => "newer"})

    assert {:ok, %{"marker" => "newer"}} =
             TestWorker.read_download_report(root, "http1", System.os_time(:second) - 60)
  end

  test "unparseable JSON is an error, not a crash", %{root: root} do
    path = Path.join(Download.reports_dir(root), "download_http1_20260905_201403.json")
    File.write!(path, "{not json")

    assert :error = TestWorker.read_download_report(root, "http1", System.os_time(:second) - 60)
  end

  test "no reports directory at all is an error, not a crash" do
    assert :error =
             TestWorker.read_download_report("/nonexistent", "http1", System.os_time(:second))
  end
end
