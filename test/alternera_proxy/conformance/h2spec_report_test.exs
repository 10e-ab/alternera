defmodule AlterneraProxy.Conformance.H2specReportTest do
  @moduledoc """
  The reverse-baseline comparison and the uniform-timeout refusal, replayed
  against the real 2026-08-22 reverse baseline
  (`test/fixtures/conformance/h2spec_reverse_sample.json`, 147 cases:
  101 / 45 / 1) rather than a hand-written matrix — the gate's whole job is
  to tell a real run from a broken one, and a hand-written "real run" would
  only test the numbers it was given.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.H2specReport

  @baseline "test/fixtures/conformance/h2spec_reverse_sample.json"

  defp baseline, do: @baseline |> File.read!() |> Jason.decode!()

  defp kase(id, overrides \\ %{}) do
    Map.merge(
      %{
        id: id,
        section: id |> String.split("/") |> Enum.drop(-1) |> Enum.join("/"),
        title: id,
        status: :pass,
        detail: nil,
        duration_ms: 3
      },
      overrides
    )
  end

  defp timeout_case(id) do
    kase(id, %{
      status: :fail,
      detail: "expected GOAWAY Frame (Error Code: PROTOCOL_ERROR) | got Timeout"
    })
  end

  describe "annotate_with_reverse/3" do
    test "a case with the same status is left exactly as it was" do
      reverse = %{"cases" => [%{"id" => "http2/6.5/1", "status" => "pass"}]}
      cases = [kase("http2/6.5/1")]

      assert {[unchanged], info} = H2specReport.annotate_with_reverse(cases, reverse, "r.json")
      assert unchanged == hd(cases)
      assert info["differing"] == []
      assert info["compared"] == 1
      assert info["report"] == "r.json"
    end

    test "a differing status is tagged, and h2spec's own text survives" do
      reverse = %{
        "cases" => [%{"id" => "http2/6.5/1", "status" => "pass"}],
        "started_at" => "2026-08-22T12:14:02Z",
        "selection" => %{"cases" => [], "exclude" => []}
      }

      cases = [
        kase("http2/6.5/1", %{
          status: :fail,
          detail: "expected SETTINGS Frame (flags:0x01) | got Timeout"
        })
      ]

      assert {[marked], info} = H2specReport.annotate_with_reverse(cases, reverse, "r.json")

      assert marked.detail ==
               "[differs-from-reverse] reverse listener: pass\n" <>
                 "expected SETTINGS Frame (flags:0x01) | got Timeout"

      # The verdict itself is NOT rewritten — the case is still a fail at
      # this door, and the annotation only says where to look.
      assert marked.status == :fail
      assert info["differing"] == ["http2/6.5/1"]
      assert info["started_at"] == "2026-08-22T12:14:02Z"
      assert info["selection"] == %{"cases" => [], "exclude" => []}
      assert info["cases"] == 1
    end

    test "a case with no detail still gets the pointer, without a stray newline" do
      reverse = %{"cases" => [%{"id" => "http2/4.1/1", "status" => "fail"}]}

      assert {[marked], _} =
               H2specReport.annotate_with_reverse([kase("http2/4.1/1")], reverse, nil)

      assert marked.detail == "[differs-from-reverse] reverse listener: fail"
    end

    test "a case the baseline never ran is not compared, and does not count" do
      reverse = %{"cases" => [%{"id" => "http2/6.5/1", "status" => "pass"}]}
      cases = [kase("http2/6.5/1"), kase("generic/4/1", %{status: :fail})]

      assert {annotated, info} = H2specReport.annotate_with_reverse(cases, reverse, nil)
      assert Enum.map(annotated, & &1.detail) == [nil, nil]
      assert info["compared"] == 1
      assert info["differing"] == []
    end

    test "a baseline with no cases key is treated as missing rather than crashing" do
      cases = [kase("http2/6.5/1")]
      assert {^cases, %{"missing" => true}} = H2specReport.annotate_with_reverse(cases, %{}, nil)
    end

    test "the real baseline compares against itself with zero differences" do
      reverse = baseline()

      cases =
        Enum.map(reverse["cases"], fn c ->
          %{
            id: c["id"],
            section: c["section"],
            title: c["title"],
            status: String.to_existing_atom(c["status"]),
            detail: c["detail"],
            duration_ms: c["duration_ms"]
          }
        end)

      assert {annotated, info} = H2specReport.annotate_with_reverse(cases, reverse, @baseline)
      assert info["compared"] == 147
      assert info["differing"] == []
      assert annotated == cases
    end
  end

  describe "validity_problems/1" do
    test "the real 147-case baseline is believed (22 of 146 executed timed out)" do
      cases =
        Enum.map(baseline()["cases"], fn c ->
          %{
            id: c["id"],
            section: c["section"],
            title: c["title"],
            status: String.to_existing_atom(c["status"]),
            detail: c["detail"],
            duration_ms: c["duration_ms"]
          }
        end)

      # Pin the shape the gate is calibrated against, so a future baseline
      # that drifts towards the limit is noticed here first.
      assert Enum.count(cases, &H2specReport.timeout?/1) == 22
      assert H2specReport.validity_problems(cases) == []
    end

    test "the F13 shape — nearly every case a timeout — is refused" do
      # 43 of 44, measured 2026-08-23 before the fix
      # (docs/H2SPEC_FORWARD_PLAN.md §2.2).
      cases =
        [kase("generic/1/1")] ++ Enum.map(2..44, &timeout_case("generic/#{&1}/1"))

      assert [problem] = H2specReport.validity_problems(cases)
      assert problem =~ "43 of 44"
      assert problem =~ "98%"
      assert problem =~ "F13"
      assert problem =~ "stopped answering"
    end

    test "a small selection is not gated, because all of it can legitimately time out" do
      cases = Enum.map(1..19, &timeout_case("http2/5.1/#{&1}"))
      assert H2specReport.validity_problems(cases) == []
    end

    test "skipped cases are not counted as executed" do
      # 17 timeouts and 3 passes among 20 executed is 85 % — over the
      # limit; the 30 skips must not dilute it back under.
      cases =
        Enum.map(1..17, &timeout_case("http2/5.1/#{&1}")) ++
          Enum.map(18..20, &kase("http2/5.1/#{&1}")) ++
          Enum.map(21..50, &kase("http2/5.1/#{&1}", %{status: :skip}))

      assert [problem] = H2specReport.validity_problems(cases)
      assert problem =~ "17 of 20"
    end

    test "exactly at the limit is believed — the gate is strictly over" do
      cases =
        Enum.map(1..16, &timeout_case("http2/5.1/#{&1}")) ++
          Enum.map(17..20, &kase("http2/5.1/#{&1}"))

      assert H2specReport.validity_problems(cases) == []
    end
  end

  describe "timeout?/1" do
    test "only h2spec's own word for it counts" do
      assert H2specReport.timeout?(timeout_case("http2/5.1/1"))

      refute H2specReport.timeout?(
               kase("http2/5.1/1", %{status: :fail, detail: "expected X | got DATA Frame"})
             )

      # A pass whose text happens to mention a timeout is still a pass.
      refute H2specReport.timeout?(kase("http2/5.1/1", %{detail: "waited, then got Timeout"}))
      refute H2specReport.timeout?(kase("http2/5.1/1", %{status: :fail, detail: nil}))
      refute H2specReport.timeout?(kase("http2/5.1/1", %{status: :skip}))
    end
  end
end
