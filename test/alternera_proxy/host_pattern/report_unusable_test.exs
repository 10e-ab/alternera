defmodule AlterneraProxy.HostPattern.ReportUnusableTest do
  @moduledoc """
  A stored entry that cannot be used is checked on every request or dial;
  `HostPattern.report_unusable/3` logs it once per node instead of each time.
  """
  # async: false — changes the global Logger level and writes node-wide :persistent_term
  # report keys.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.HostPattern

  setup do
    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)
    :ok
  end

  test "the same entry is reported once, a different one again" do
    entry = "bad-#{System.unique_integer([:positive])}-*-*"

    first = capture_log(fn -> HostPattern.report_unusable("Subject", entry, "is bad") end)
    second = capture_log(fn -> HostPattern.report_unusable("Subject", entry, "is bad") end)
    other = capture_log(fn -> HostPattern.report_unusable("Other subject", entry, "is bad") end)

    assert first =~ entry
    assert first =~ "reported once per node"
    # capture_log takes every process's lines: another test's warning may
    # land in it, so look for this entry rather than for silence.
    refute second =~ entry
    assert other =~ "Other subject"
  end

  test "match?/3 with an unparseable string pattern reports it once and matches nothing" do
    pattern = "a..#{System.unique_integer([:positive])}.example"

    first = capture_log(fn -> refute HostPattern.match?(pattern, "a.example", nil) end)
    second = capture_log(fn -> refute HostPattern.match?(pattern, "a.example", nil) end)

    assert first =~ pattern
    refute second =~ pattern
  end

  test "split_host/1 trims a host the port parser does not take apart" do
    assert HostPattern.split_host("  API.example.com.  ") == {"api.example.com", nil}
    assert HostPattern.split_host(" [::1]:8443 ") == {"::1", 8443}
  end
end
