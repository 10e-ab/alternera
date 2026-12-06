defmodule Mix.Tasks.Docs.VerifyReportTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AlterneraWeb.UserDocs
  alias Mix.Tasks.Docs.VerifyReport

  test "--help prints usage" do
    assert capture_io(fn -> VerifyReport.run(["--help"]) end) =~ "mix docs.verify_report"
  end

  test "passes when every written page is verified against the current release" do
    output = capture_io(fn -> VerifyReport.run([]) end)
    assert output =~ UserDocs.app_version()
    assert output =~ "no stale pages"
  end

  test "lists the stale pages and fails against a newer release" do
    output =
      capture_io(fn ->
        assert_raise Mix.Error, ~r/stale/, fn -> VerifyReport.run(["--against", "999.0.0"]) end
      end)

    for page <- UserDocs.all(), not page.generated, not page.external do
      assert output =~ ~r/^  #{page.slug}\s+verified #{Regex.escape(page.verified)}$/m
    end

    # A package page from outside this project is named, not listed as stale.
    for page <- UserDocs.all(), page.external do
      assert output =~ page.slug
      refute output =~ ~r/^  #{page.slug}\s+verified/m
    end

    for page <- UserDocs.all(), page.generated, do: refute(output =~ page.slug)
  end

  test "refuses a value that is not a version" do
    assert_raise Mix.Error, ~r/version/, fn -> VerifyReport.run(["--against", "soon"]) end
  end
end
