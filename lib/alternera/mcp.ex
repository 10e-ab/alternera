defmodule Alternera.Mcp do
  @moduledoc """
  MCP Domain for Alternera tools
  """

  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      Alternera.{
        Alerts,
        Assistant,
        Conformance,
        Conversations,
        Download,
        Editing,
        ExportImport,
        Intakes,
        Landscape,
        Observatory,
        Pipelines,
        Plugins,
        Proxy,
        Review,
        SSL,
        Search,
        Specs,
        Telemetry,
        Work,
        Testing,
        Workers
      }
    ],
    exports: :all

  use Ash.Domain,
    extensions: [AshAi, AshJsonApi.Domain],
    validate_config_inclusion?: false

  alias Alternera.Mcp.PipelineGuide
  alias Alternera.Mcp.TestGuide

  tools do
    tool :search_http_proxy_logs, Alternera.Mcp.ProxyTools, :search_http_proxy_logs do
      description """
      Search recorded HTTP exchanges, newest first. Give request_id, or a time
      range: hours, or date_from/date_to. Times are UTC. Text filters take |
      for OR; the host is matched with url_contains. Rows are short, at most
      `limit`; more: true says others match too, and get_http_traffic_timeline
      counts them. detail: true, or a request_id, adds headers and bodies.
      simulated rows were sent by a simulation, not by a client.
      """
    end

    tool :get_http_traffic_timeline, Alternera.Mcp.ProxyTools, :get_http_traffic_timeline do
      description """
      Count the HTTP exchanges that match a search, in total and per time bucket: the
      Search page's timeline. Same filters as search_http_proxy_logs, without its limit, so
      it answers "how many calls to X last week" exactly. Needs date_from/date_to or hours.
      """
    end

    tool :get_http_exchange_body, Alternera.Mcp.ProxyTools, :get_http_exchange_body do
      description """
      Download the full body content for a specific HTTP exchange.

      This tool retrieves the complete request or response body for a given exchange ID.
      Use the search_http_proxy_logs tool first to find exchanges and check if full body
      content is available (body_info.full_body_available).

      Parameters:
      - exchange_id: UUID of the HTTP exchange
      - body_type: Either "request" or "response"

      Returns:
      - content: The full body content (text or Base64-encoded binary)
      - encoding: "text" or "base64"
      - content_type: MIME type
      - size: Original size in bytes
      - returned_size: Size of content returned (may be less if truncated to fit MCP limits)
      - is_truncated: Whether content was truncated
      - storage_type: How the body is stored (inline_text, inline_binary, or file)

      Note: Due to MCP protocol limits, responses are capped at ~1MB. For larger bodies,
      only a truncated version will be returned with a clear truncation indicator.
      """
    end

    # Testing tools
    tool :list_tests, Alternera.Mcp.TestingTools, :list_tests do
      description """
      List tests (mocks and spies) in the order the matcher tries them,
      filtered by type ("mock" or "spy") and enabled. Short rows (id,
      name, host_pattern, conditions one line each, status_code,
      updated_at); detail: true answers each test whole. total and
      truncated say how many there are beyond limit (default 100).

      A test with update_available true or a last_execution_result of error
      or failure is in the test review: see list_review_items.
      """
    end

    tool :get_test, Alternera.Mcp.TestingTools, :get_test do
      description """
      Get a specific test by ID.

      Returns the full test details including conditions, assertions, and response configuration.
      as_text: true answers it as text (YAML), the form check_test_changes takes.
      A test with update_available true or a last_execution_result of error
      or failure is in the test review: see list_review_items.
      """
    end

    tool :get_test_guide, Alternera.Mcp.TestingTools, :get_test_guide do
      description """
      How to write a mock or a spy, with examples: which requests a test
      takes (host_pattern and condition rows), a mock's answer and
      response_script, a spy's assertions. Read it before create_test;
      a change to a pipeline does not need it.
      """
    end

    tool :create_test, Alternera.Mcp.TestingTools, :create_test do
      description """
      Create a new test (mock or spy). Read get_test_guide first (once per
      conversation): the condition rows, a mock's answer, a spy's
      assertions.
      """
    end

    tool :update_test, Alternera.Mcp.TestingTools, :update_test do
      description """
      Update an existing test.

      Only provided fields will be updated. expected_updated_at (the test's
      updated_at as you read it) refuses the update as stale if the test
      changed since. While people or agents have the test's draft open the
      update is refused (the error starts with editing_session_open and
      names them): join with join_editing_session (kind "test") to work in
      the draft, or pass force: true to save anyway, which marks the open
      drafts as diverged.
      """
    end

    tool :delete_test, Alternera.Mcp.TestingTools, :delete_test do
      description """
      Delete a test by ID.

      Returns confirmation of deletion.
      """
    end

    tool :list_test_executions, Alternera.Mcp.TestingTools, :list_test_executions do
      description """
      List test execution history with optional filtering.

      Shows when tests matched requests and their results, newest first.
      Without test_id only the latest day, week or month is read.
      Supports filtering by test_id, execution_result (success/failure/error), and execution_type (mock/assert).
      """
    end

    tool :create_test_from_exchange,
         Alternera.Mcp.TestingTools,
         :create_test_from_exchange do
      description """
      Create a test from an existing HTTP exchange.

      This copies the request and response data from a captured HTTP exchange
      to create a new mock or spy test. Useful for quickly creating tests
      based on real traffic.

      Parameters:
      - exchange_id: UUID of the HTTP exchange to create test from
      - type: "mock" or "spy"
      - name: Optional custom name (auto-generated if not provided)
      - enabled: Whether test is active (default: true)
      - priority: Test ordering priority (default: 100)
      """
    end

    # Across every mock and spy at once (`Mcp.TestExploreTools`): what an
    # agent would otherwise learn by reading the tests one by one.
    tool :grep_tests, Alternera.Mcp.TestExploreTools, :grep_tests do
      description """
      Regex over every mock's and spy's text (the YAML get_test with
      as_text gives), like grep: each hit with test, line and field
      (conditions[1]). Finds any text at once: a host, path, header,
      status, script call. Masked values read as the mask.
      """
    end

    tool :find_test_references, Alternera.Mcp.TestExploreTools, :find_test_references do
      description """
      Which mocks and spies name something. host: tests whose host_pattern
      takes it, and host/url rows naming it (any_host counts the tests
      without one). path: tests whose path/url rows match it. header,
      query: rows, response headers, assertions. variable: {{NAME}} uses.
      environment (id), label (key). No name: every name of the kind,
      counted.
      """
    end

    tool :lint_tests, Alternera.Mcp.TestExploreTools, :lint_tests do
      description """
      Findings across all mocks and spies, each with a severity: tests an
      earlier one always takes first (shadowed) or that match the same
      requests (duplicate), condition rows that match nothing, {{NAME}}
      variables and environments that are gone, tests without conditions,
      and tests no request matched in days. A finding with fix can be
      applied with save_test_changes lint_fixes.
      """
    end

    # Several mocks and spies changed as one (`Mcp.TestRefactorTools`).
    tool :check_test_changes, Alternera.Mcp.TestRefactorTools, :check_test_changes do
      description """
      Check several mocks' and spies' changes together, saving nothing:
      changes [{test, text}] (text as get_test as_text gives it; {text,
      create: true} adds one, {test, delete: true} deletes one), each
      test's changed lines and fields, refused as the save would refuse
      it. With undo (an earlier save's) or lint_fixes, check those.
      """
    end

    tool :rename_in_tests, Alternera.Mcp.TestRefactorTools, :rename_in_tests do
      description """
      Preview a rename in every mock and spy, as check_test_changes: a host
      (host_pattern and host/url rows), a header or query parameter (rows,
      assertions, response headers), {{VARIABLE}} references, or a label
      key. Saves nothing.
      """
    end

    tool :replace_in_tests, Alternera.Mcp.TestRefactorTools, :replace_in_tests do
      description """
      Preview a regex replaced per line in every mock's and spy's text, as
      check_test_changes. Saves nothing.
      """
    end

    tool :replay_test_changes, Alternera.Mcp.TestRefactorTools, :replay_test_changes do
      description """
      Replay a change of mocks and spies (changes, rename, replace, undo or
      lint_fixes, as save_test_changes takes them) on the newest recorded
      requests: lists the exchanges that would reach another test, or the
      same mock with a different answer (by name, no values). Saves nothing.
      """
    end

    tool :save_test_changes, Alternera.Mcp.TestRefactorTools, :save_test_changes do
      description """
      Save several mocks and spies in one transaction, all or none: changes
      ([{test, text, expected_updated_at?}], create: true or delete: true
      too), or rename or replace with the arguments previewed, or
      lint_fixes. A test changed since it was read is refused. Returns
      undo: pass it back as undo to restore what was saved.
      """
    end

    # Scenario tools
    tool :list_scenarios, Alternera.Mcp.TestingTools, :list_scenarios do
      description "List test scenarios with optional filtering."
    end

    tool :get_scenario, Alternera.Mcp.TestingTools, :get_scenario do
      description "Get a specific scenario by ID."
    end

    tool :create_scenario, Alternera.Mcp.TestingTools, :create_scenario do
      description "Create a new test scenario."
    end

    tool :update_scenario, Alternera.Mcp.TestingTools, :update_scenario do
      description "Update an existing scenario."
    end

    tool :delete_scenario, Alternera.Mcp.TestingTools, :delete_scenario do
      description "Delete a scenario by ID."
    end

    tool :run_scenario, Alternera.Mcp.TestingTools, :run_scenario do
      description "Execute a test scenario."
    end

    tool :list_scenario_executions, Alternera.Mcp.TestingTools, :list_scenario_executions do
      description "List scenario execution history."
    end

    # Pipelines tools
    tool :list_pipelines, Alternera.Mcp.PipelinesTools, :list_pipelines do
      description """
      List pipelines, a short row each. To find the ones that match a host or
      use something, use grep_pipelines.
      """
    end

    # Across every pipeline at once (`Mcp.PipelineExploreTools`): what an
    # agent would otherwise learn by reading the pipelines one by one.
    tool :grep_pipelines, Alternera.Mcp.PipelineExploreTools, :grep_pipelines do
      description """
      Regex over every pipeline's YAML text (as get_pipeline_text gives
      it), like grep: each hit with pipeline, line, field and step. Finds
      any text at once: a URL, header, secret, store, Lua call.
      """
    end

    tool :find_pipeline_references,
         Alternera.Mcp.PipelineExploreTools,
         :find_pipeline_references do
      description """
      Where a name is used across all pipelines and tests, Lua included.
      pipeline: callers (transitive: also through others), calls, tests,
      tests mocking its steps; no name: every pipeline with its callers
      and calls (finds private pipelines nothing calls). plugin: its
      steps; if_turned_off: those that would fail or skip. store,
      context, var, input, inner, step_output: places that read, write
      or declare it. step: also the tests that mock its call.
      secret: steps using it. No name: every name of the kind, counted.
      """
    end

    tool :lint_pipelines, Alternera.Mcp.PipelineExploreTools, :lint_pipelines do
      description """
      Findings across all pipelines and tests: private pipelines nothing
      calls, calls to disabled ones, stores read but never written (or the
      reverse), mocks of steps that are gone, inputs never read, enabled
      pipelines without tests, pipelines that never run behind an earlier
      one, pipelines and steps no traffic reached in days, and runs of
      steps repeated across pipelines. A finding with fix can be applied
      with save_pipeline_changes lint_fixes.
      """
    end

    # Where pipelines spend their time and reductions, per step
    # (`Mcp.PipelinePerformanceTools`): no recorded value in any answer.
    tool :explain_exchange_performance,
         Alternera.Mcp.PipelinePerformanceTools,
         :explain_exchange_performance do
      description """
      Which steps cost an exchange its time and reductions: each pipeline
      that ran on it as a step tree with every step's own time (µs),
      reductions and outbound time, a called pipeline's steps under its
      Call step, the exchanges its Request steps made through the proxy
      followed, and the costliest steps ranked. No recorded values.
      """
    end

    tool :get_pipeline_performance,
         Alternera.Mcp.PipelinePerformanceTools,
         :get_pipeline_performance do
      description """
      The tenant's pipelines ranked by cost over a window (pipeline
      metrics, else their executions): matched, failed, steps' time,
      reductions avg/p95/total, step timeouts. With pipeline: also its
      steps ranked by reductions and time from its newest executions, a
      called pipeline's steps and the exchanges its Request steps made
      through the proxy included.
      """
    end

    tool :find_costly_exchanges,
         Alternera.Mcp.PipelinePerformanceTools,
         :find_costly_exchanges do
      description """
      The pipeline executions with the most reductions or step time in a
      window, optionally of one pipeline: exchange id, pipeline, reductions,
      step time, status. Pass an exchange id to explain_exchange_performance.
      """
    end

    # Recorded requests of an old system through a new pipeline
    # (`Mcp.FlowCompareTools`).
    tool :compare_traffic_with_pipeline,
         Alternera.Mcp.FlowCompareTools,
         :compare_traffic_with_pipeline do
      description """
      Is a new pipeline ready to replace an old system? Runs requests the
      old one handled through it, the backends answering from the recording,
      and lists what differs: answers, backend calls changed, missing or
      extra, failed steps. Sends and saves nothing. It runs this one pipeline,
      not the others that match the same request, so a difference a later
      pipeline puts right still shows.
      """
    end

    # Integrations moved here from another platform (`Mcp.MigrationTools`).
    tool :list_migrations, Alternera.Mcp.MigrationTools, :list_migrations do
      description """
      The integrations being moved here from another platform: who answers in
      each environment, how the last comparison came out, what blocks a
      switch, what is next.
      """
    end

    tool :get_migration, Alternera.Mcp.MigrationTools, :get_migration do
      description """
      One migration: the same, and its differences, failures first, each with
      an example exchange id and both values, cut short.
      """
    end

    tool :create_migration, Alternera.Mcp.MigrationTools, :create_migration do
      description """
      Start a migration: a name, its reverse sites and which requests. Its
      pipeline then answers no client until it is switched to.
      """
    end

    tool :update_migration, Alternera.Mcp.MigrationTools, :update_migration do
      description """
      Change a migration's pipeline, sites, requests or name, or turn Compare
      on or off in an environment.
      """
    end

    tool :compare_migration, Alternera.Mcp.MigrationTools, :compare_migration do
      description """
      Run a migration's newest recorded requests through its pipeline where
      Compare is on. Answers what is new and what is fixed. After a switch
      it sends copies of requests that only read to the old platform.
      """
    end

    tool :decide_migration_differences,
         Alternera.Mcp.MigrationTools,
         :decide_migration_differences do
      description """
      Accept a difference as the new way, ignore it, or open it again. Only on
      the user's word, after you told them what differs.
      """
    end

    tool :switch_migration, Alternera.Mcp.MigrationTools, :switch_migration do
      description """
      Let the new pipeline or the old platform answer clients in one
      environment, from the next request on, or mark it as done. Only when
      the user asks; they confirm each time.
      """
    end

    # Several pipelines changed as one (`Mcp.PipelineRefactorTools`).
    tool :check_pipeline_changes,
         Alternera.Mcp.PipelineRefactorTools,
         :check_pipeline_changes do
      description """
      Check several pipelines' texts together, saving nothing: each one's
      changed lines and removes, and the tests of every changed pipeline
      and its callers run with all the changes in place. With undo (an
      earlier save's), check undoing that save; with lint_fixes, check
      applying lint findings' fixes. With replay: N, also run
      each changed pipeline old and new on its last N recorded exchanges
      and list those answered differently (by name, no values).
      """
    end

    tool :rename_in_pipelines, Alternera.Mcp.PipelineRefactorTools, :rename_in_pipelines do
      description """
      Preview a rename everywhere it is used, as check_pipeline_changes:
      a store (all pipelines, Lua too), a pipeline's var or step (its mocks
      too) or a key of a step's output, an input, inner or context name
      pipeline declares (callers and nested pipelines too), or a pipeline's
      own name (the Calls and scripts that name it). Saves nothing.
      """
    end

    tool :replace_in_pipelines, Alternera.Mcp.PipelineRefactorTools, :replace_in_pipelines do
      description """
      Preview a regex replaced per line in every pipeline's text, as
      check_pipeline_changes. Saves nothing.
      """
    end

    tool :extract_pipeline, Alternera.Mcp.PipelineRefactorTools, :extract_pipeline do
      description """
      Preview moving a run of a pipeline's steps into a new private
      pipeline that a Call step in their place runs (variables they read
      become its inputs; refused when the caller needs something back),
      as check_pipeline_changes. Saves nothing.
      """
    end

    tool :inline_pipeline, Alternera.Mcp.PipelineRefactorTools, :inline_pipeline do
      description """
      Preview replacing a Call step with the called pipeline's steps (its
      inputs written to variables first; delete_callee deletes it), as
      check_pipeline_changes. Saves nothing.
      """
    end

    tool :create_pipeline_tests_from_traffic,
         Alternera.Mcp.PipelineRefactorTools,
         :create_pipeline_tests_from_traffic do
      description """
      Save a pipeline test from a recent recorded exchange for each
      pipeline named, or each enabled pipeline without tests (lint's
      untested; a private one: a call test). Names the tests made and the
      pipelines skipped, with why.
      """
    end

    tool :save_pipeline_changes,
         Alternera.Mcp.PipelineRefactorTools,
         :save_pipeline_changes do
      description """
      Save several pipelines in one transaction, all or none: changes
      ([{pipeline, text}], create: true or delete: true too), or rename,
      replace, extract or inline with the arguments previewed, or
      lint_fixes (lint findings' fix values). Refused when tests fail
      unless allow_failing_tests. Returns undo: pass it back as undo to
      restore what was saved.
      """
    end

    tool :get_pipeline, Alternera.Mcp.PipelinesTools, :get_pipeline do
      description """
      Get a specific pipeline by ID.

      Returns the full pipeline details including conditions, steps and
      declared parameters and context, and callers: the other pipelines that call it
      (id, name, and calls: each calling step's step_id and the input names
      it passes), which keep it from being deleted. To change a pipeline,
      read it with get_pipeline_text instead: the same pipeline, smaller,
      in the form save_pipeline_text takes back.
      """
    end

    tool :get_pipeline_responses, Alternera.Mcp.PipelinesTools, :get_pipeline_responses do
      description """
      The statuses a pipeline may answer with, nothing run: its steps', its
      pivot's, its unanswered errors', each outer pipeline's, and the
      proxy's own (sign-in, usage plan, access block).
      """
    end

    # The format itself (`Mcp.PipelineGuide`, about 13,000 tokens) is
    # get_pipeline_guide's result, not part of this description: a client
    # sends every tool's description with every model request.
    tool :create_pipeline, Alternera.Mcp.PipelinesTools, :create_pipeline do
      description """
      Create a new pipeline. Read the format with get_pipeline_guide first
      (once per conversation): the sections, steps, conditions, locations,
      errors and limits a save enforces. describe_pipelines lists the plugins
      and the vocabulary as data, and validate_pipeline checks a pipeline
      before saving it.
      """
    end

    tool :get_pipeline_guide, Alternera.Mcp.PipelinesTools, :get_pipeline_guide do
      description """
      The pipeline format: how create_pipeline and update_pipeline take a
      pipeline (sections, steps, try and choice nodes, conditions,
      locations, parameters, context, errors and limits), as a save
      enforces it. Read it before writing or changing a pipeline.
      """
    end

    tool :list_recipes, Alternera.Mcp.PipelinesTools, :list_recipes do
      description """
      Lists the tenant's own pipeline recipes (id, slug, title, category,
      and whether one is stale: its test no longer passes) and the shipped
      ones. Read one with get_pipeline_guide topic recipe:<slug>.
      """
    end

    tool :save_recipe, Alternera.Mcp.PipelinesTools, :save_recipe do
      description """
      Saves a tenant recipe (a pipeline and its passing tests) when the
      user asks: pipeline_text and tests_text, or pipeline_id for a stored
      one.
      """
    end

    tool :delete_recipe, Alternera.Mcp.PipelinesTools, :delete_recipe do
      description "Deletes one of the tenant's recipes by its id (list_recipes)."
    end

    tool :get_pipeline_text, Alternera.Mcp.PipelinesTools, :get_pipeline_text do
      description """
      A pipeline as YAML text, the form the editor's Text layout shows:
      every field and step in one piece, smaller than get_pipeline. Edit
      it and pass it whole to save_pipeline_text. With request: that
      request's own draft of the pipeline (request draft).
      """
    end

    tool :check_pipeline_text, Alternera.Mcp.PipelinesTools, :check_pipeline_text do
      description """
      Check a pipeline's YAML text without saving: what save_pipeline_text
      would refuse, each problem with its line. With pipeline_id, checked
      as a change of that pipeline; with request too, of its request draft.
      """
    end

    tool :save_pipeline_text, Alternera.Mcp.PipelinesTools, :save_pipeline_text do
      description """
      Save a pipeline from its whole YAML text (as get_pipeline_text gives
      it): with pipeline_id over that pipeline, else as a new one. A
      list the text leaves out is saved empty; a field left out keeps its
      value. A text that does not pass the save check is refused with each
      problem's line. expected_updated_at (from
      get_pipeline_text) refuses the save if it changed since;
      force as update_pipeline takes it. For a request, always give
      request and pipeline_id: that saves its request draft, the
      tests first, the text once they are agreed on.
      """
    end

    tool :create_pipeline_from_exchange,
         Alternera.Mcp.PipelinesTools,
         :create_pipeline_from_exchange do
      description """
      Create a pipeline from a recorded HTTP exchange: it matches requests
      like that one (host, method, path) and no steps; add them with
      update_pipeline.
      """
    end

    tool :update_pipeline, Alternera.Mcp.PipelinesTools, :update_pipeline do
      description """
      Update an existing pipeline.

      Only provided fields will be updated, in the format get_pipeline_guide
      describes; a section given replaces that section. Steps keep their
      step ids when sent back with them. A step's "enabled": false disables
      it (kept, not run); true or no key enables it. validate_pipeline with
      pipeline_id checks an update without saving it. While people or
      agents have unsaved edits of the pipeline open the update is refused (the
      error starts with editing_session_open and names them): join with
      join_editing_session to work in their unsaved edits, or pass force: true to
      save anyway, which marks the open edits as diverged. Returns the
      pipeline with warnings: what the save warned about (a Call omitting a
      required parameter, a declared parameter no step reads, a caller
      passing what this pipeline does not declare).
      """
    end

    tool :delete_pipeline, Alternera.Mcp.PipelinesTools, :delete_pipeline do
      description """
      Delete a pipeline by ID.

      Returns confirmation of deletion. Associated pipeline executions will also be deleted.
      """
    end

    # Pipeline releases
    tool :list_pipeline_releases, Alternera.Mcp.PipelinesTools, :list_pipeline_releases do
      description """
      The tenant's pipeline releases, newest first: number, name, state (ready, active or earlier) and the pipeline revisions each holds. The same as GET /tenants/:tenant_id/pipeline-releases.
      """
    end

    tool :create_pipeline_release, Alternera.Mcp.PipelinesTools, :create_pipeline_release do
      description """
      A ready release: the chosen pipelines pinned at their current revisions, with their tests frozen. Nothing live changes until it is activated. The same as POST /tenants/:tenant_id/pipeline-releases.
      """
    end

    tool :activate_pipeline_release,
         Alternera.Mcp.PipelinesTools,
         :activate_pipeline_release do
      description """
      Make a release live: traffic gets its revisions at once. In environment_id, else in the default environment (needs release control). The same as POST /tenants/:tenant_id/pipeline-releases/:id/activate.
      """
    end

    tool :promote_pipeline_release,
         Alternera.Mcp.PipelinesTools,
         :promote_pipeline_release do
      description """
      Make a release live in the next environment after the furthest one it is live in, skipping environments that follow saves; the default environment (Live) is last and needs release control. The same as POST /tenants/:tenant_id/pipeline-releases/:id/promote.
      """
    end

    tool :roll_back_pipeline_release,
         Alternera.Mcp.PipelinesTools,
         :roll_back_pipeline_release do
      description """
      Go back to a release, in environment_id or, without it, in the default environment (a new release with its set, which needs release control). The same as POST /tenants/:tenant_id/pipeline-releases/:id/rollback.
      """
    end

    tool :list_environments, Alternera.Mcp.PipelinesTools, :list_environments do
      description """
      The environments in order, Live (the default) last: each one's release and pipeline revisions. The same as GET /tenants/:tenant_id/pipeline-releases/environments.
      """
    end

    tool :discard_pipeline_release,
         Alternera.Mcp.PipelinesTools,
         :discard_pipeline_release do
      description """
      Delete a ready release. An activated release is the log and is refused. The same as DELETE /tenants/:tenant_id/pipeline-releases/:id.
      """
    end

    tool :export_pipeline_release, Alternera.Mcp.PipelinesTools, :export_pipeline_release do
      description """
      A release's file as YAML: its pipelines at the pinned revisions and the tests it froze, recorded values masked for you. An import lands it as a ready release. The same as GET /tenants/:tenant_id/pipeline-releases/:id/export.
      """
    end

    tool :set_pipeline_release_control,
         Alternera.Mcp.PipelinesTools,
         :set_pipeline_release_control do
      description """
      Switch release control on or off, as the Releases tab's switch does. Turning control on releases what is served now; off, what is stored goes live. The same as POST /tenants/:tenant_id/pipeline-releases/control.
      """
    end

    # Pipeline tests (spec 067 S11)
    tool :list_pipeline_tests, Alternera.Mcp.PipelinesTools, :list_pipeline_tests do
      description """
      List the tenant's pipeline tests: name, labels, enabled, owning pipeline, latest stored outcome and when, and pending staleness updates. No recorded value. The same as GET /tenants/:tenant_id/pipeline-tests.
      """
    end

    tool :get_pipeline_test, Alternera.Mcp.PipelinesTools, :get_pipeline_test do
      description """
      One pipeline test: its input (the request), stubs (the upstream's and each call's recorded answer), expectations, ignore rules and store seed, masked as the monitor masks them for you. The same as GET /tenants/:tenant_id/pipeline-tests/:id.
      """
    end

    tool :create_pipeline_test, Alternera.Mcp.PipelinesTools, :create_pipeline_test do
      description """
      Save a recorded exchange as a pipeline test. Its expectations come from a run on the saved pipelines; refused, saying why, for an exchange that did not complete, has no final status, was cut short, or that the saved pipelines no longer apply to. The same as POST /tenants/:tenant_id/pipeline-tests/from-exchange.
      """
    end

    tool :update_pipeline_test, Alternera.Mcp.PipelinesTools, :update_pipeline_test do
      description """
      Change the pipeline test fields you pass. Refused as stale if changed since expected_updated_at. The same as PATCH /tenants/:tenant_id/pipeline-tests/:id.
      """
    end

    tool :delete_pipeline_test, Alternera.Mcp.PipelinesTools, :delete_pipeline_test do
      description """
      Delete a pipeline test with its stubs. The same as DELETE /tenants/:tenant_id/pipeline-tests/:id.
      """
    end

    tool :pipeline_test_history, Alternera.Mcp.PipelinesTools, :pipeline_test_history do
      description """
      A pipeline test's last 20 stored results: when, the outcome, and the owner's version it ran against (version N, saved at); who saved that version where version history is licensed. The same as GET /tenants/:tenant_id/pipeline-tests/:id/history.
      """
    end

    tool :run_pipeline_tests, Alternera.Mcp.PipelinesTools, :run_pipeline_tests do
      description """
      Run pipeline tests on the saved pipelines, in the proxy, sending nothing, and store the run (trigger api). For when the user asks to run or verify tests, or after you changed the pipeline; not to explain past traffic. scope: {\"test_id\": id}, {\"pipeline_id\": id}, {\"labels\": [[key, value], ...]} or {\"all\": true}; {\"request\", \"pipeline_id\"}: a request draft. Returns the run id, the counts and each result with its failing expectations, masked. The same as POST /tenants/:tenant_id/pipeline-tests/run.
      """
    end

    tool :run_pipeline_tests_on_draft,
         Alternera.Mcp.PipelinesTools,
         :run_pipeline_tests_on_draft do
      description """
      Run a pipeline's enabled tests against a change, given as preview_pipeline takes one (the fields given replace the stored ones). Nothing is stored. Returns each result with its failing expectations, masked. The same as POST /tenants/:tenant_id/pipeline-tests/run-draft.
      """
    end

    tool :accept_pipeline_test_result,
         Alternera.Mcp.PipelinesTools,
         :accept_pipeline_test_result do
      description """
      Accept new result: the test runs on the saved pipelines and that run becomes its expectations. Refused as stale if changed since expected_updated_at. The same as POST /tenants/:tenant_id/pipeline-tests/:id/accept.
      """
    end

    tool :pipeline_test_ignorable, Alternera.Mcp.PipelinesTools, :pipeline_test_ignorable do
      description """
      Run a pipeline test on the saved pipelines and list each failing expectation (masked) with the fields ignore_pipeline_test_field takes for it: a header, or JSON body paths. The same as GET /tenants/:tenant_id/pipeline-tests/:id/ignorable.
      """
    end

    tool :ignore_pipeline_test_field,
         Alternera.Mcp.PipelinesTools,
         :ignore_pipeline_test_field do
      description """
      Ignore this field: field is {\"header\": name} (this test only) or {\"body_path\": \"$.path\"}; scope \"test\" (default) or \"tenant\" (a body path, left out of every test of the tenant, mocks included; tenant admins only). The owner's tests then run again and are stored. The same as POST /tenants/:tenant_id/pipeline-tests/:id/ignore.
      """
    end

    tool :pipeline_test_updates, Alternera.Mcp.PipelinesTools, :pipeline_test_updates do
      description """
      A pipeline test's pending staleness updates: which stub, when found, the status, header and body changes (masked), and what each may ignore. The same as GET /tenants/:tenant_id/pipeline-tests/:id/updates.
      """
    end

    tool :check_pipeline_test_staleness,
         Alternera.Mcp.PipelinesTools,
         :check_pipeline_test_staleness do
      description """
      Check a pipeline test's recorded answers against the traffic recorded since, as for mocks. Needs the test_staleness feature. Returns how many stubs were checked and the pending updates. The same as POST /tenants/:tenant_id/pipeline-tests/:id/check-staleness.
      """
    end

    tool :update_pipeline_test_answer,
         Alternera.Mcp.PipelinesTools,
         :update_pipeline_test_answer do
      description """
      Update the saved answer: the stub takes the answer of the update's exchange, and the owner's tests run again and are stored. The same as POST /tenants/:tenant_id/pipeline-tests/updates/:candidate_id/update-answer.
      """
    end

    tool :ignore_pipeline_test_update_field,
         Alternera.Mcp.PipelinesTools,
         :ignore_pipeline_test_update_field do
      description """
      Ignore a field of a staleness update in the pipeline test's rules (field and scope as ignore_pipeline_test_field); the update goes when the rule covers all of it. The same as POST /tenants/:tenant_id/pipeline-tests/updates/:candidate_id/ignore.
      """
    end

    tool :dismiss_pipeline_test_update,
         Alternera.Mcp.PipelinesTools,
         :dismiss_pipeline_test_update do
      description """
      Dismiss a staleness update: the saved answer stays as it is. The same as POST /tenants/:tenant_id/pipeline-tests/updates/:candidate_id/dismiss.
      """
    end

    tool :list_pipeline_test_runs, Alternera.Mcp.PipelinesTools, :list_pipeline_test_runs do
      description """
      The tenant's stored pipeline test runs of the last hours (default 24), newest first: trigger, who or which schedule, scope, counts. The same as GET /tenants/:tenant_id/pipeline-test-runs.
      """
    end

    tool :get_pipeline_test_run, Alternera.Mcp.PipelinesTools, :get_pipeline_test_run do
      description """
      One stored pipeline test run with each result and its failing expectations, masked. The same as GET /tenants/:tenant_id/pipeline-test-runs/:id.
      """
    end

    tool :list_pipeline_test_schedules,
         Alternera.Mcp.PipelinesTools,
         :list_pipeline_test_schedules do
      description """
      The tenant's pipeline test schedules. The same as GET /tenants/:tenant_id/pipeline-test-schedules.
      """
    end

    tool :set_pipeline_test_schedule,
         Alternera.Mcp.PipelinesTools,
         :set_pipeline_test_schedule do
      description """
      Schedule the tests of a pipeline (pipeline_id) or of a Pipelines tree node (labels, [[key, value], ...]) with a cron expression. The same as POST /tenants/:tenant_id/pipeline-test-schedules.
      """
    end

    tool :update_pipeline_test_schedule,
         Alternera.Mcp.PipelinesTools,
         :update_pipeline_test_schedule do
      description """
      Change a pipeline test schedule's cron expression or enabled flag. The same as PATCH /tenants/:tenant_id/pipeline-test-schedules/:id.
      """
    end

    tool :delete_pipeline_test_schedule,
         Alternera.Mcp.PipelinesTools,
         :delete_pipeline_test_schedule do
      description """
      Remove a pipeline test schedule. The same as DELETE /tenants/:tenant_id/pipeline-test-schedules/:id.
      """
    end

    tool :list_pipeline_executions,
         Alternera.Mcp.PipelinesTools,
         :list_pipeline_executions do
      description """
      List pipeline execution history with optional filtering.

      Shows when pipelines matched requests and their results.
      Supports filtering by pipeline_id, success status, and limit.
      """
    end

    tool :validate_pipeline, Alternera.Mcp.PipelinesTools, :validate_pipeline do
      description """
      Check a pipeline as create_pipeline (or, with pipeline_id,
      update_pipeline) would save it, without saving. Returns valid, errors
      (field, section, node, message), warnings and sections as save would
      store them.
      """
    end

    tool :preview_pipeline, Alternera.Mcp.PipelinesTools, :preview_pipeline do
      description """
      Run a pipeline (stored, the fields given, or its YAML text as
      text) against a recorded exchange without sending anything: match, request and response before
      and after, bodies and each step's outcome, masked for you. For a
      pipeline another calls, inputs passes the parameters as a Call would
      (a missing required one fails with input_error); for a wrapper,
      outer_values gives what the pipelines inside it write to its wrapper
      parameters; context_values gives the context the pipelines around it
      wrote.
      """
    end

    tool :run_pipeline_step, Alternera.Mcp.PipelinesTools, :run_pipeline_step do
      description """
      Run one step that reaches outside (a Request step) for real against
      the pipeline's linked exchange and save its output, so previews of
      the steps after it work. Sends and records the call. Needs edit rights.
      """
    end

    tool :forget_pipeline_step_output,
         Alternera.Mcp.PipelinesTools,
         :forget_pipeline_step_output do
      description """
      Drop the saved output of a played pipeline step.
      """
    end

    tool :use_recorded_pipeline_call,
         Alternera.Mcp.PipelinesTools,
         :use_recorded_pipeline_call do
      description """
      Save, as a step's output, the call the step made when the linked
      exchange went through the pipeline on live traffic. Sends nothing.
      """
    end

    tool :describe_pipelines, Alternera.Mcp.PipelinesTools, :describe_pipelines do
      description """
      Describe the plugins (settings, sections, phases) and the pipeline
      vocabulary (locations, conditions, error types, limits) as data. Call
      it before writing a pipeline.
      """
    end

    tool :list_pipeline_plugins, Alternera.Mcp.PipelinesTools, :list_pipeline_plugins do
      description """
      List the pipeline plugins installed on this proxy: id, name,
      description, source (built_in, configured or experimental), the
      application and version each comes from, and whether this
      installation's licence allows it. describe_pipelines has their
      settings.
      """
    end

    # Editing a pipeline together with others (lease participants in a session)
    tool :list_editing_sessions, Alternera.Mcp.EditingTools, :list_editing_sessions do
      description """
      List the pipelines and tests open in the editor, with the unsaved
      edits people or agents share there (not a request's draft) (kind "pipeline" or "test" to see one kind): kind, document_id
      ("new:..." for one not saved yet), name, rev, diverged (the saved
      document changed under the edits) and who is
      in it (name, participant_kind user or agent, mode edit or watch, focus).
      Join one with join_editing_session.
      """
    end

    tool :join_editing_session, Alternera.Mcp.EditingTools, :join_editing_session do
      description """
                  Join the unsaved edits of a pipeline in the open editor, to read and
                  change them together with the people in it. Not a request's
                  draft: that is save_pipeline_text with request. kind "test"
                  does the same for a test (editing a test needs tenant_admin or
                  developer). Pass the pipeline's document_id (its id), or omit it to
                  start a new pipeline. watch: true only reads (any role);
                  editing a pipeline needs tenant_admin or developer. Returns a token for the other editing tools and the
                  document, rev, errors, changes (what the edits change against
                  the saved pipeline, with who), activity, participants, diverged.
                  Nothing is locked: if you and someone else change the same field the
                  later change wins. Your place expires after 5 minutes without a call;
                  any editing call renews it. The operations apply_editing_ops takes,
                  and the whole loop, follow.

                  """ <> PipelineGuide.editing() <> "\n" <> TestGuide.editing()
    end

    tool :get_editing_changes, Alternera.Mcp.EditingTools, :get_editing_changes do
      description """
      What the others did in the joined open editor after since_rev: ops (each with
      by, at, rev), the new rev, errors, changes, activity, participants and
      diverged. Call it in a loop with the rev you last saw, before you
      apply operations that depend on what is there. If since_rev is older
      than the history kept, resync is true and the whole snapshot comes
      back instead.
      """
    end

    tool :apply_editing_ops, Alternera.Mcp.EditingTools, :apply_editing_ops do
      description """
      Apply operations (at most 100, in order) to the unsaved edits of a joined editor; the people
      in it see them at once, named by your API key. Pass base_rev, the rev
      you last saw. Returns one result per operation (applied, gone,
      watching, denied or {invalid: message}), the new rev, and others: the
      operations other participants made after base_rev. An operation on a node
      that was removed meanwhile is gone. Nothing is saved until
      commit_editing_session.
      """
    end

    tool :apply_editing_text, Alternera.Mcp.EditingTools, :apply_editing_text do
      description """
      Change a joined pipeline's unsaved edits to what a YAML text says, in one
      call: join with text: true to get their text, change it, and
      pass the whole text back. It is read and checked as a save would
      check it; when it does not read or fails the check, nothing changes
      and each problem comes back with its line. Otherwise what differs is
      applied as your operations, which the people there see.
      Returns changes (how many operations landed), rev, failed (an
      operation refused, with why) and warnings. Nothing is saved until
      commit_editing_session.
      """
    end

    tool :commit_editing_session, Alternera.Mcp.EditingTools, :commit_editing_session do
      description """
      Save the unsaved edits as the pipeline itself (or test), as any editor does (the
      version is yours, subject to your key's role). If it was changed
      outside the editor meanwhile, committed is false and base_moved says
      by whom, when, and what they changed (diff). close: true also leaves.
      A pipeline that fails validation is refused with the reasons.
      """
    end

    tool :focus_editing_session, Alternera.Mcp.EditingTools, :focus_editing_session do
      description """
      Tell the people in a joined editor what you are about to work on,
      before a change that takes you a while (rewriting a script,
      translating a body): node and field say where (as in the operations),
      note says what, in a few words. Their editor puts your chip there and
      shows "<your key's name> is working on ...: <note>" until your next
      apply_editing_ops lands, which moves your chip to what you changed.
      Call it whenever you start on a different place.
      """
    end

    tool :leave_editing_session, Alternera.Mcp.EditingTools, :leave_editing_session do
      description """
      Leave a joined editor. What others did stays; unsaved
      edits are kept for whoever continues.
      """
    end

    tool :preview_editing_draft, Alternera.Mcp.EditingTools, :preview_editing_draft do
      description """
      Run a joined pipeline's unsaved edits, as they stand now, against a recorded
      exchange without sending anything: what preview_pipeline answers for
      a stored pipeline (match, request and response before and after,
      each phase's outcomes and stop, bodies, exchange), masked for you.
      Use it to see what your changes do before you save. exchange_id
      defaults to the pipeline's linked exchange. Only pipelines; join
      first. For a request draft: preview_pipeline with request.
      """
    end

    tool :preview_editing_draft_outcomes,
         Alternera.Mcp.EditingTools,
         :preview_editing_draft_outcomes do
      description """
      Run a joined pipeline draft against a recorded exchange, as
      preview_editing_draft does, and return only what the pipeline's
      configuration decided, no value from the exchange: match (matched,
      host, whether each condition holds), and per phase each step's id,
      plugin, outcome (applied, skipped, failed, responded, ...) and
      error_type, how the phase stopped (answer status, error type), the
      names of the headers that changed, and per body whether it changed
      or why it was skipped. Error messages are left out, since they may
      quote recorded values.
      """
    end

    # The tenant's test review, shared with the people in it (spec 060)
    tool :list_review_items, Alternera.Mcp.ReviewTools, :list_review_items do
      description """
      List what the test review holds: pending update candidates (a newer
      exchange suggests a mock's response is out of date; oldest first) and
      failing tests (enabled, latest execution since the last save failed).
      kind "updates" or "failures" for one list; test_ids or label
      ("key=value" on the tests' labels) narrow it. Each item has item (the
      id the other review tools take), the test, for an update its
      comparison (update, status_only or body_drift), and claimed_by, the
      people and agents on it now. Capped at 200 per list (truncated says
      so). Needs no session. Tests with update_available or a failing
      last_execution_result in list_tests are in it.
      """
    end

    tool :join_review_session, Alternera.Mcp.ReviewTools, :join_review_session do
      description """
      Join the tenant's shared test review, the one people have open on the
      Tests page, to claim items and leave proposals. The workflow:
      list_review_items, join_review_session, focus_review_item on the item
      you take (others then skip it), get_review_item to read it, then
      propose_review_verdict (a person sees it in their review and takes it
      with one click) or apply_review_verdict (writes immediately, no draft
      and no commit; a dismissed change is not offered again until
      restore_dismissed_change or an edit of the mock), and
      leave_review_session. Returns a token for the other review tools, your
      participant_id, who is in the review, open proposals and seq. Your
      place expires after 5 minutes without a call; any review call renews
      it. Without the collaborative-editing licence a second person is not
      let in, agents always are.
      """
    end

    tool :get_review_changes, Alternera.Mcp.ReviewTools, :get_review_changes do
      description """
      What happened in the review after since_seq (the seq you have): the
      decisions people and agents made, proposals, who is in and on which
      item, and the open proposals. truncated: true when the history no
      longer reaches back that far.
      """
    end

    tool :focus_review_item, Alternera.Mcp.ReviewTools, :focus_review_item do
      description """
      Say which item you are on, with a short note ("checking whether
      $.requestId is volatile"). People's Next skips items someone else is
      on. Omit item to step off. Not a lock: anyone can still decide the
      item.
      """
    end

    tool :get_review_item, Alternera.Mcp.ReviewTools, :get_review_item do
      description """
      Read one review item. An update candidate: the test, comparison
      (update, status_only, body_drift), similarity_score, whether the
      status code changed, headers_diff, response_diff (cut at 64 KiB), and
      the staleness run's diff_summary (paired-on, volatile_paths). A
      failure: the test's latest failed execution with each assertion's id,
      type, operator, expected, actual, passed, reason and whether it is
      acceptable (accept_assertions can take its observed value). This is
      recorded traffic: values are masked the way the Tests page masks them
      unless your key may read unmasked (masked: true says so). Needs no
      session.
      """
    end

    tool :list_dismissed_changes, Alternera.Mcp.ReviewTools, :list_dismissed_changes do
      description """
      List a mock's dismissed changes that the staleness check now keeps
      hidden: a later exchange carrying the same change is not offered again
      while the mock's response stays as it was. Each has item (for
      restore_dismissed_change), comparison (update, status_only,
      body_drift), changes (body, headers, status), detected_at,
      dismissed_at and dismissed_reason. Newest first, at most 200
      (truncated: true says the list was cut there; older dismissals of the
      mock are not consulted either). No recorded values. Needs no session.
      """
    end

    tool :restore_dismissed_change, Alternera.Mcp.ReviewTools, :restore_dismissed_change do
      description """
      Take a dismissal back: the candidate is pending again (back in
      list_review_items, the mock shows update_available) and later checks
      offer its change again. item is from list_dismissed_changes. Writes at
      once; not_dismissed when it was applied or already restored. Needs
      developer or tenant_admin. Needs no session.
      """
    end

    tool :propose_review_verdict, Alternera.Mcp.ReviewTools, :propose_review_verdict do
      description """
      Leave a suggested verdict on an item with a reason; a person sees it
      in their review and takes it with one click. Writes nothing to the
      test. One proposal per item, a newer one replaces it; a decision on
      the item clears it. verdict and args are those of
      apply_review_verdict.
      """
    end

    tool :apply_review_verdict, Alternera.Mcp.ReviewTools, :apply_review_verdict do
      description """
      Carry out a verdict on an item now; it writes at once, there is no
      draft. Update candidate: accept_all (status, headers and body into the
      mock, candidate applied; not for body_drift or status_only), accept_body,
      accept_headers (args.skip_headers: names to keep as they are),
      accept_status, dismiss (args.reason; the change stays hidden until
      restore_dismissed_change or an edit of the mock),
      mark_applied, ignore_body_path (args.path) and ignore_header
      (args.name), which add a rule to this test. Failure: accept_assertions
      (args.assertion_ids, default every acceptable assertion) copies the
      observed values into the test's assertions. Refused with a code:
      already_settled (someone decided the candidate first), stale (the test
      changed after you read it: read it again), not_allowed,
      not_licensed, invalid_rule. Moves your focus to the item. Tenant-wide
      ignore rules go through update_tenant_testing.
      """
    end

    tool :leave_review_session, Alternera.Mcp.ReviewTools, :leave_review_session do
      description """
      Leave the review. Your proposals stay for people to take.
      """
    end

    tool :match_test_pipelines, Alternera.Mcp.PipelinesTools, :match_test_pipelines do
      description """
      Run a request (method, url, headers) through the tenant's enabled
      pipelines without sending it: which pipelines matched, in order, what
      each step did, and the request before and after. A dry run: a Request
      step says what it would call (would_call) instead of calling.
      """
    end

    # Admin tools - User Lookup
    tool :search_users, Alternera.Mcp.AdminTools, :search_users do
      description "Search users by email or name. Requires super_admin role."
    end

    tool :create_user, Alternera.Mcp.AdminTools, :create_user do
      description "Create a new user account. Requires super_admin role."
    end

    tool :update_user_admin_status, Alternera.Mcp.AdminTools, :update_user_admin_status do
      description "Update user admin status or disable/enable account. Requires super_admin."
    end

    # Admin tools - Clients
    tool :list_clients, Alternera.Mcp.AdminTools, :list_clients do
      description "List clients for the current tenant."
    end

    tool :create_client, Alternera.Mcp.AdminTools, :create_client do
      description "Create a client. Returns generated username and password."
    end

    tool :update_client, Alternera.Mcp.AdminTools, :update_client do
      description """
      Update a client's display name, active status, auth mode, groups
      or the reverse sites its API keys sign in at.
      Also pins the compiled mock/spy version served to this client
      (mock_version/spy_version; setting a non-nil value requires the
      compiled_clients license) or clears pins back to the tenant
      default via clear_version_pins (mock, spy), which is never gated.
      Which pipelines it runs follows its environment, not a pin.
      """
    end

    tool :delete_client, Alternera.Mcp.AdminTools, :delete_client do
      description "Delete a client (fails if used in exchanges)."
    end

    tool :regenerate_client, Alternera.Mcp.AdminTools, :regenerate_client do
      description "Regenerate client credentials. Returns new password."
    end

    tool :list_client_api_keys, Alternera.Mcp.AdminTools, :list_client_api_keys do
      description "List a client's API keys (name, first characters, active, expiry)."
    end

    tool :create_client_api_key, Alternera.Mcp.AdminTools, :create_client_api_key do
      description """
      Mint an API key a client signs in with at reverse sites. Returns
      the key once.
      """
    end

    tool :add_client_secret, Alternera.Mcp.AdminTools, :add_client_secret do
      description """
      Add a client ID and secret a client already has from another platform,
      for reverse sites that accept the client_secret method.
      """
    end

    tool :update_client_api_key, Alternera.Mcp.AdminTools, :update_client_api_key do
      description "Rename, turn off or on, or change the expiry of a client's API key."
    end

    tool :delete_client_api_key, Alternera.Mcp.AdminTools, :delete_client_api_key do
      description "Delete a client's API key; it stops signing in on the next request."
    end

    tool :list_trusted_issuers, Alternera.Mcp.AdminTools, :list_trusted_issuers do
      description "List the identity providers whose JWTs reverse sites may sign clients in with."
    end

    tool :create_trusted_issuer, Alternera.Mcp.AdminTools, :create_trusted_issuer do
      description """
      Trust an identity provider (iss, key set URL, audiences) for JWT
      sign-in at reverse sites.
      """
    end

    tool :update_trusted_issuer, Alternera.Mcp.AdminTools, :update_trusted_issuer do
      description "Rename, turn off or on, or change what a trusted issuer trusts."
    end

    tool :delete_trusted_issuer, Alternera.Mcp.AdminTools, :delete_trusted_issuer do
      description "Delete a trusted issuer; its tokens stop signing in on the next request."
    end

    tool :list_pipeline_triggers,
         Alternera.Mcp.TriggerTools,
         :list_pipeline_triggers do
      description """
      List the tenant's pipeline triggers (a pipeline run on cron, at an
      interval or continuously, or once per message from a source) with
      their counters and last run.
      """
    end

    tool :get_pipeline_trigger, Alternera.Mcp.TriggerTools, :get_pipeline_trigger do
      description "One pipeline trigger with its settings, counters and last 50 runs."
    end

    tool :save_pipeline_trigger, Alternera.Mcp.TriggerTools, :save_pipeline_trigger do
      description """
      Create a pipeline trigger or change one (trigger_id), switching it
      on or off with enabled.
      """
    end

    tool :delete_pipeline_trigger,
         Alternera.Mcp.TriggerTools,
         :delete_pipeline_trigger do
      description "Delete a pipeline trigger and its state."
    end

    tool :run_pipeline_trigger_now,
         Alternera.Mcp.TriggerTools,
         :run_pipeline_trigger_now do
      description "Start one run of an enabled pipeline trigger now."
    end

    tool :list_schemas, Alternera.Mcp.SchemaTools, :list_schemas do
      description "List the tenant's stored JSON Schemas and what refers to each."
    end

    tool :get_schema, Alternera.Mcp.SchemaTools, :get_schema do
      description "Read one stored JSON Schema by name, with its body."
    end

    tool :save_schema, Alternera.Mcp.SchemaTools, :save_schema do
      description """
      Create or change a stored JSON Schema, which a Validate JSON step refers
      to as {"$ref": "registry:<name>"}.
      """
    end

    tool :format_yaml, Alternera.Mcp.SchemaTools, :format_yaml do
      description "Format a schema's or an OpenAPI document's YAML, comments kept; saves nothing."
    end

    tool :delete_schema, Alternera.Mcp.SchemaTools, :delete_schema do
      description "Delete a stored JSON Schema nothing refers to."
    end

    tool :list_api_definitions, Alternera.Mcp.ApiDefinitionTools, :list_api_definitions do
      description "List the tenant's API definitions (OpenAPI 3.1 documents)."
    end

    tool :get_api_definition, Alternera.Mcp.ApiDefinitionTools, :get_api_definition do
      description "Read one API definition by name, with its OpenAPI document."
    end

    tool :save_api_definition, Alternera.Mcp.ApiDefinitionTools, :save_api_definition do
      description "Create or change an API definition: an OpenAPI 3.1 document over hosts or a reverse site."
    end

    tool :import_api_definition, Alternera.Mcp.ApiDefinitionTools, :import_api_definition do
      description """
      Import an OpenAPI 3.0 or 3.1 file as an API definition; its
      components.schemas become registry schemas.
      """
    end

    tool :generate_api_definition,
         Alternera.Mcp.ApiDefinitionTools,
         :generate_api_definition do
      description "Write an OpenAPI 3.1 document from the pipelines under some hosts, without saving it."
    end

    tool :infer_api_definition,
         Alternera.Mcp.ApiDefinitionTools,
         :infer_api_definition do
      description "Infer an OpenAPI 3.1 document from recorded traffic, without saving it."
    end

    tool :check_api_definition_traffic,
         Alternera.Mcp.ApiDefinitionTools,
         :check_api_definition_traffic do
      description "Check recorded traffic against an API definition."
    end

    tool :get_api_definition_drift,
         Alternera.Mcp.ApiDefinitionTools,
         :get_api_definition_drift do
      description "Compare an API definition with the pipelines that handle its operations."
    end

    tool :add_pipeline_to_api_definition,
         Alternera.Mcp.ApiDefinitionTools,
         :add_pipeline_to_api_definition do
      description "Add a pipeline's operations to an API definition's document and save it."
    end

    tool :get_api_definition_drift_fixes,
         Alternera.Mcp.ApiDefinitionTools,
         :get_api_definition_drift_fixes do
      description "List the fixes for an API definition's drift."
    end

    tool :check_api_definition_drift_fixes,
         Alternera.Mcp.ApiDefinitionTools,
         :check_api_definition_drift_fixes do
      description "Preview drift fixes without saving."
    end

    tool :apply_api_definition_drift_fixes,
         Alternera.Mcp.ApiDefinitionTools,
         :apply_api_definition_drift_fixes do
      description "Save drift fixes to the definition and pipelines."
    end

    tool :list_api_definition_releases,
         Alternera.Mcp.ApiDefinitionTools,
         :list_api_definition_releases do
      description "List an API definition's releases: version, revision, dependencies, schemas."
    end

    tool :release_api_definition,
         Alternera.Mcp.ApiDefinitionTools,
         :release_api_definition do
      description "Release an API definition as stored under a new MAJOR.MINOR.PATCH version."
    end

    tool :make_api_definition_version_active,
         Alternera.Mcp.ApiDefinitionTools,
         :make_api_definition_version_active do
      description "Make a release of an API definition its Active version."
    end

    tool :delete_api_definition, Alternera.Mcp.ApiDefinitionTools, :delete_api_definition do
      description "Delete an API definition; its registry schemas are kept."
    end

    tool :list_api_examples, Alternera.Mcp.ApiExampleTools, :list_api_examples do
      description "List an API definition's examples: request-and-response scenarios per operation."
    end

    tool :get_api_example, Alternera.Mcp.ApiExampleTools, :get_api_example do
      description "Read one API example's scenario as YAML."
    end

    tool :generate_api_example, Alternera.Mcp.ApiExampleTools, :generate_api_example do
      description "Make an API example's YAML from its operation's schemas, unsaved."
    end

    tool :save_api_example, Alternera.Mcp.ApiExampleTools, :save_api_example do
      description "Create or change an API example of an operation."
    end

    tool :delete_api_example, Alternera.Mcp.ApiExampleTools, :delete_api_example do
      description "Delete an API example."
    end

    tool :list_systems, Alternera.Mcp.SystemTools, :list_systems do
      description "List the tenant's external systems in short, with their hosts."
    end

    tool :get_system, Alternera.Mcp.SystemTools, :get_system do
      description """
      Read a system by id or key: its endpoints and the reverse sites, pipelines, API
      definitions, auth profiles and certificates whose host matches them.
      """
    end

    tool :get_system_traffic, Alternera.Mcp.SystemTools, :get_system_traffic do
      description "A system's traffic per host and in total over the last days."
    end

    tool :list_unassigned_hosts, Alternera.Mcp.SystemTools, :list_unassigned_hosts do
      description "The upstream hosts traffic reached that no system claims, busiest first."
    end

    tool :create_system, Alternera.Mcp.SystemTools, :create_system do
      description "Create a system with its endpoints (exact hosts or *.domain, optional :port)."
    end

    tool :update_system, Alternera.Mcp.SystemTools, :update_system do
      description "Change a system's name, key, kind, description, lifecycle or criticality."
    end

    tool :delete_system, Alternera.Mcp.SystemTools, :delete_system do
      description "Delete a system and its endpoints; nothing else changes."
    end

    tool :add_system_endpoint, Alternera.Mcp.SystemTools, :add_system_endpoint do
      description "Add an endpoint to a system, for every environment or one."
    end

    tool :update_system_endpoint, Alternera.Mcp.SystemTools, :update_system_endpoint do
      description "Change an endpoint's host pattern or environment."
    end

    tool :delete_system_endpoint, Alternera.Mcp.SystemTools, :delete_system_endpoint do
      description "Remove an endpoint from its system."
    end

    tool :dismiss_hosts, Alternera.Mcp.SystemTools, :dismiss_hosts do
      description "Leave hosts out of the unassigned hosts."
    end

    tool :restore_hosts, Alternera.Mcp.SystemTools, :restore_hosts do
      description "Bring dismissed hosts back to the unassigned hosts."
    end

    tool :list_specs, Alternera.Mcp.SpecTools, :list_specs do
      description "List the tenant's specs (what happens today for each thing that flows between systems) with their participants, pipelines and how many scenarios are proven."
    end

    tool :get_spec, Alternera.Mcp.SpecTools, :get_spec do
      description "Read a spec by id or name: its scenarios under their features, as Markdown or JSON with ids."
    end

    tool :save_spec, Alternera.Mcp.SpecTools, :save_spec do
      description "Create a spec, or bring one up to a document of features; its links stay. Then link_spec, save_spec_flow, save_spec_data."
    end

    tool :delete_spec, Alternera.Mcp.SpecTools, :delete_spec do
      description "Delete a spec with its scenarios and links."
    end

    tool :save_spec_scenario, Alternera.Mcp.SpecTools, :save_spec_scenario do
      description "Add or change a spec's scenario: sentence, Given, When, Then, feature or place."
    end

    tool :remove_spec_scenario, Alternera.Mcp.SpecTools, :remove_spec_scenario do
      description "Delete a scenario of a spec and its links to tests."
    end

    tool :ask_about_spec_scenario, Alternera.Mcp.SpecTools, :ask_about_spec_scenario do
      description "Set or clear a scenario's open question: ask instead of guessing."
    end

    tool :get_spec_history, Alternera.Mcp.SpecTools, :get_spec_history do
      description "What changed on a spec, newest first: who, when, and the wording before and after."
    end

    tool :undo_spec_change, Alternera.Mcp.SpecTools, :undo_spec_change do
      description "Put back what one entry of a spec's history changed."
    end

    tool :link_spec, Alternera.Mcp.SpecTools, :link_spec do
      description "Point a spec at a system (with its role), a pipeline or an API definition."
    end

    tool :unlink_spec, Alternera.Mcp.SpecTools, :unlink_spec do
      description "Take a system, a pipeline or an API definition off a spec."
    end

    tool :save_spec_flow, Alternera.Mcp.SpecTools, :save_spec_flow do
      description "Add a flow between a spec's systems, or change one: its ends, what it passes, its pipeline."
    end

    tool :remove_spec_flow, Alternera.Mcp.SpecTools, :remove_spec_flow do
      description "Remove a flow from a spec's landscape."
    end

    tool :save_spec_data, Alternera.Mcp.SpecTools, :save_spec_data do
      description "Add a row to the data that moves in a spec, or change one."
    end

    tool :remove_spec_data, Alternera.Mcp.SpecTools, :remove_spec_data do
      description "Remove a row from the data that moves in a spec."
    end

    tool :link_scenario_test, Alternera.Mcp.SpecTools, :link_scenario_test do
      description "Say that a pipeline test proves a spec's scenario. For a request's scenario or draft: plan_request."
    end

    tool :unlink_scenario_test, Alternera.Mcp.SpecTools, :unlink_scenario_test do
      description "Take a pipeline test off a scenario."
    end

    tool :list_people, Alternera.Mcp.PeopleTools, :list_people do
      description "List the tenant's people and teams with their parts in systems and their access."
    end

    tool :get_person, Alternera.Mcp.PeopleTools, :get_person do
      description "Read a person or team by id or exact name: their record, parts in systems and access."
    end

    tool :create_person, Alternera.Mcp.PeopleTools, :create_person do
      description "Add a person or a team: who asks for, decides about or is told about systems."
    end

    tool :update_person, Alternera.Mcp.PeopleTools, :update_person do
      description "Change a person or team; omitted fields stay, an empty text clears."
    end

    tool :delete_person, Alternera.Mcp.PeopleTools, :delete_person do
      description "Delete a person or team and their parts in systems."
    end

    tool :set_person_part, Alternera.Mcp.PeopleTools, :set_person_part do
      description """
      Give a person a part in a system (decides, looks_after, is_told,
      outside_contact), change it, or remove it with none. One person decides per system.
      """
    end

    tool :list_request_types, Alternera.Mcp.IntakeTools, :list_request_types do
      description "List the request types: the forms requests are filed against."
    end

    tool :get_request_type, Alternera.Mcp.IntakeTools, :get_request_type do
      description "Read a request type by id or key: its fields at the current or a given version."
    end

    tool :save_request_type, Alternera.Mcp.IntakeTools, :save_request_type do
      description "Create or change a request type; changed fields make a new version."
    end

    tool :archive_request_type, Alternera.Mcp.IntakeTools, :archive_request_type do
      description "Archive a request type, or restore it."
    end

    tool :copy_request_type, Alternera.Mcp.IntakeTools, :copy_request_type do
      description "Copy a request type with its current fields."
    end

    tool :list_requests, Alternera.Mcp.IntakeTools, :list_requests do
      description "List requests, newest first, by status, type, requester, assignee, system or text."
    end

    tool :get_request, Alternera.Mcp.IntakeTools, :get_request do
      description "Read a request before working on it: answers, what is missing, scenarios, links, request drafts, and flow: the page's steps, how to take each. Or as Markdown."
    end

    tool :create_request, Alternera.Mcp.IntakeTools, :create_request do
      description "Create a new request, as a draft, with the answers known. To start building one: change_request_status."
    end

    tool :update_request, Alternera.Mcp.IntakeTools, :update_request do
      description "Write a request's answers, systems, flows or data (a coming change with starts_on); answers merge. Returns what is still missing. Never submits."
    end

    tool :delete_request, Alternera.Mcp.IntakeTools, :delete_request do
      description "Delete a request with its conversation, documents and tasks."
    end

    tool :submit_request, Alternera.Mcp.IntakeTools, :submit_request do
      description "Submit a draft request for approval, once nothing required is missing."
    end

    tool :list_request_changes, Alternera.Mcp.IntakeTools, :list_request_changes do
      description "A request's changes since its first submit, and its coming changes."
    end

    tool :change_request_status, Alternera.Mcp.IntakeTools, :change_request_status do
      description "Move a request to another status, with a note: in_progress starts building it."
    end

    tool :create_pipeline_draft, Alternera.Mcp.IntakeTools, :create_pipeline_draft do
      description "Create a request's own draft of a pipeline, or of every pipeline it names, to change instead of the pipeline. Then save_pipeline_text with request."
    end

    tool :discard_pipeline_draft, Alternera.Mcp.IntakeTools, :discard_pipeline_draft do
      description "Throw away a request's draft of a pipeline, with its tests."
    end

    tool :assign_request, Alternera.Mcp.IntakeTools, :assign_request do
      description "Say who builds a request."
    end

    tool :link_request, Alternera.Mcp.IntakeTools, :link_request do
      description "Link a pipeline, API definition, site, client or other request to a request."
    end

    tool :unlink_request, Alternera.Mcp.IntakeTools, :unlink_request do
      description "Take a link off a request; what it linked stays."
    end

    tool :list_messages, Alternera.Mcp.ConversationTools, :list_messages do
      description """
      What was said about a request, a system or a person (on, id), oldest
      first, each with who said it; a system's include its requests'. On a
      person, which: said (by them) or about (them).
      """
    end

    tool :add_message, Alternera.Mcp.ConversationTools, :add_message do
      description "Add a note, a question, or what someone else said: kind mail, chat, call or meeting, with author; copy mails the author a copy to correct."
    end

    tool :suggest_answers, Alternera.Mcp.ConversationTools, :suggest_answers do
      description """
      Suggest the request answers a message changes ({answer, value, reason}).
      They show under the message; a person applies or dismisses each.
      """
    end

    tool :list_documents, Alternera.Mcp.ConversationTools, :list_documents do
      description "The documents of a request, a system or a person: files, pages and generated documents."
    end

    tool :read_document, Alternera.Mcp.ConversationTools, :read_document do
      description "A page's or generated document's text, or a text file's content."
    end

    tool :write_page, Alternera.Mcp.ConversationTools, :write_page do
      description "Write a Markdown page on a request, a system or a person, or change one (page)."
    end

    tool :list_tasks, Alternera.Mcp.WorkTools, :list_tasks do
      description "The tasks of the tenant, a request, a system or a person: who does each and its state."
    end

    tool :add_task, Alternera.Mcp.WorkTools, :add_task do
      description "Add a task, on a request, a system or nothing, for anyone or nobody yet."
    end

    tool :update_task, Alternera.Mcp.WorkTools, :update_task do
      description "Tick a task off (state done), change it or comment."
    end

    tool :start_task, Alternera.Mcp.WorkTools, :start_task do
      description "Start a task given to the assistant; its time is counted from here."
    end

    tool :finish_task, Alternera.Mcp.WorkTools, :finish_task do
      description "Finish a task given to the assistant, or leave it waiting for an answer."
    end

    tool :list_pipeline_changes, Alternera.Mcp.WorkTools, :list_pipeline_changes do
      description "The pipeline revisions made for a task, or the tasks a pipeline's revisions were made for."
    end

    tool :link_pipeline_change, Alternera.Mcp.WorkTools, :link_pipeline_change do
      description "Link pipeline revisions to the task they were made for, when a save missed it. Tenant admin or developer."
    end

    tool :unlink_pipeline_change, Alternera.Mcp.WorkTools, :unlink_pipeline_change do
      description "Take pipeline revisions away from a task they were not made for. Tenant admin or developer."
    end

    tool :plan_request, Alternera.Mcp.WorkTools, :plan_request do
      description "Write a request's analysis, its plan with the pipelines it changes, estimate, checked sections, and its scenarios with the tests that prove each."
    end

    tool :list_alerts, Alternera.Mcp.AlertTools, :list_alerts do
      description "The tenant's alerts: what is happening, on which system, its state, who has it and how it ended."
    end

    tool :get_alert, Alternera.Mcp.AlertTools, :get_alert do
      description "One alert by ALR-<n>: its timeline, who was told, and the same alert before."
    end

    tool :raise_alert, Alternera.Mcp.AlertTools, :raise_alert do
      description "Raise an alert on a system in a sentence, or raise the open one with that sentence again."
    end

    tool :update_alert, Alternera.Mcp.AlertTools, :update_alert do
      description "Take an alert, give it back, keep it quiet, add a note, close it with how it ended, or open it again."
    end

    tool :alert_rules, Alternera.Mcp.AlertTools, :alert_rules do
      description "Alternera's watched rules: their numbers, who is told, urgency, quiet hours and the systems that differ; change them (a tenant admin)."
    end

    tool :own_alert_rules, Alternera.Mcp.AlertTools, :own_alert_rules do
      description "The tenant's own alert rules on the calls to a system; delete one (a tenant admin)."
    end

    tool :save_own_alert_rule, Alternera.Mcp.AlertTools, :save_own_alert_rule do
      description "Add or change an own alert rule: which calls, when it is raised, the alert's text, who is told (a tenant admin)."
    end

    tool :search_solved_before, Alternera.Mcp.AlertTools, :search_solved_before do
      description "Search Solved before, what went wrong before and what ended it: by words, a system, or an alert."
    end

    tool :get_solved_before, Alternera.Mcp.AlertTools, :get_solved_before do
      description "One Solved before entry: its sections, the additions waiting for a check and how it has done."
    end

    tool :draft_solved_before, Alternera.Mcp.AlertTools, :draft_solved_before do
      description "Draft a Solved before entry, or additions to one, for a person to check."
    end

    tool :list_usage_plans, Alternera.Mcp.UsagePlanTools, :list_usage_plans do
      description "List the tenant's usage plans: the rate and quota each lets one client send."
    end

    tool :create_usage_plan, Alternera.Mcp.UsagePlanTools, :create_usage_plan do
      description """
      Create a usage plan (a rate, a daily or monthly quota, or both) to
      assign to clients, trusted issuers and reverse sites.
      """
    end

    tool :update_usage_plan, Alternera.Mcp.UsagePlanTools, :update_usage_plan do
      description "Rename, tighten or loosen a usage plan."
    end

    tool :delete_usage_plan, Alternera.Mcp.UsagePlanTools, :delete_usage_plan do
      description "Delete a usage plan that nothing is assigned to."
    end

    tool :get_client_usage, Alternera.Mcp.UsagePlanTools, :get_client_usage do
      description "Show what one client has used of its usage plan's quota today and this month, per site."
    end

    tool :reset_client_usage, Alternera.Mcp.UsagePlanTools, :reset_client_usage do
      description "Start one client's rate and quota again on every node, at every site."
    end

    tool :get_token_signing_keys, Alternera.Mcp.AdminTools, :get_token_signing_keys do
      description "Show the issuer and key set URL upstreams verify client identity tokens with, and the key that signs now."
    end

    tool :rotate_token_signing_key, Alternera.Mcp.AdminTools, :rotate_token_signing_key do
      description "Make a new client-identity-token signing key; the old one stays published for a day."
    end

    tool :list_client_jwt_subjects,
         Alternera.Mcp.AdminTools,
         :list_client_jwt_subjects do
      description "List the token subjects (issuer and subject) a client signs in as."
    end

    tool :create_client_jwt_subject,
         Alternera.Mcp.AdminTools,
         :create_client_jwt_subject do
      description """
      Map a trusted issuer's token subject to a client, so that JWT
      signs in as the client.
      """
    end

    tool :delete_client_jwt_subject,
         Alternera.Mcp.AdminTools,
         :delete_client_jwt_subject do
      description "Remove a subject mapping; the token stops signing in as the client."
    end

    # Admin tools - Tenant Members
    tool :list_tenant_members, Alternera.Mcp.AdminTools, :list_tenant_members do
      description "List members of the current tenant with roles."
    end

    tool :add_tenant_member, Alternera.Mcp.AdminTools, :add_tenant_member do
      description "Add a user to the current tenant with a role (tenant_admin, developer, log_viewer)."
    end

    tool :update_member_role, Alternera.Mcp.AdminTools, :update_member_role do
      description "Update a tenant member's role or disabled status."
    end

    tool :remove_tenant_member, Alternera.Mcp.AdminTools, :remove_tenant_member do
      description "Remove a member from the current tenant."
    end

    # Admin tools - Variables
    tool :list_variables, Alternera.Mcp.AdminTools, :list_variables do
      description "List variables for the current tenant. Secret values are masked."
    end

    tool :get_variable, Alternera.Mcp.AdminTools, :get_variable do
      description "Get a variable by ID."
    end

    tool :create_variable, Alternera.Mcp.AdminTools, :create_variable do
      description "Create a variable. Referenced in tests as {{KEY}}. Can be secret (encrypted)."
    end

    tool :update_variable, Alternera.Mcp.AdminTools, :update_variable do
      description "Update a variable's key, value, description, or secret status."
    end

    tool :delete_variable, Alternera.Mcp.AdminTools, :delete_variable do
      description "Delete a variable."
    end

    # Resource tools (spec 069): generic over every hosted resource
    tool :list_resources, Alternera.Mcp.ResourceTools, :list_resources do
      description """
      The tenant's resources (reference data such as currencies, units of measure, VAT codes):
      `name` ("<package>.<resource>", the `resource` argument of the other resource tools),
      `label`, `lookup_key`, `fields`, `mcp_actions` (the actions open to MCP) and
      `calculations` (for run_resource_calculation). Start here.
      """
    end

    tool :query_resource_records, Alternera.Mcp.ResourceTools, :query_resource_records do
      description """
      A page of a resource's records and the `count` that match. `filter`: field to a value or
      to {"op", "value"} (eq, not_eq, contains, gt, gte, lt, lte), AND-ed. `query`: an advanced
      and/or/not tree (describe_resource_search_fields); `search`: a simple text, in the
      `search_in` fields. `sort`: ["-code"]; `limit` at most 200 (default 50); `offset`.
      """
    end

    tool :get_resource_record, Alternera.Mcp.ResourceTools, :get_resource_record do
      description """
      One record by `id` or `key` (its lookup key value, e.g. "SEK"); `not_found` if none.
      """
    end

    tool :create_resource_record, Alternera.Mcp.ResourceTools, :create_resource_record do
      description """
      Create a record from `fields` (decimals and dates as strings, a reference as the target's id);
      `invalid` names each wrong field. Needs tenant_admin.
      """
    end

    tool :update_resource_record, Alternera.Mcp.ResourceTools, :update_resource_record do
      description """
      Change the `fields` given of a record found by `id` or `key`; `invalid` names each wrong
      field. Needs tenant_admin.
      """
    end

    tool :delete_resource_record, Alternera.Mcp.ResourceTools, :delete_resource_record do
      description """
      Delete a record found by `id` or `key`; `restricted` names the records still referring to
      it. Needs tenant_admin; most resources do not open delete to MCP.
      """
    end

    tool :run_resource_calculation,
         Alternera.Mcp.ResourceTools,
         :run_resource_calculation do
      description """
      Run one of a resource's `calculations` (list_resources), e.g. a currency conversion, with
      `input` (argument to value). Reads only; returns `result`.
      """
    end

    tool :list_resource_changes, Alternera.Mcp.ResourceTools, :list_resource_changes do
      description """
      Who changed which records of a resource and when, newest first: `action`, `at`, `by`,
      `changes` (field to from/to). `id` or `key` for one record; `since` (ISO 8601); `limit`.
      """
    end

    # The Resources page's searches: its fields, and its saved searches
    tool :describe_resource_search_fields,
         Alternera.Mcp.ResourceSearchTools,
         :describe_resource_search_fields do
      description """
      A resource's searchable fields with their operators and values, and the advanced query
      tree's shape: what query_resource_records' `query` and a saved resource search take.
      """
    end

    tool :list_resource_saved_searches,
         Alternera.Mcp.ResourceSearchTools,
         :list_resource_saved_searches do
      description """
      The Resources page's saved searches you may read (own and shared), of one `resource` or
      all: id, name, resource, mode, shared, owned_by_me.
      """
    end

    tool :get_resource_saved_search,
         Alternera.Mcp.ResourceSearchTools,
         :get_resource_saved_search do
      description """
      One saved resource search: its query or simple search, sort, and `url` on the Resources page.
      """
    end

    tool :create_resource_saved_search,
         Alternera.Mcp.ResourceSearchTools,
         :create_resource_saved_search do
      description """
      Save a search of a resource for the Resources page: an advanced `query` or a simple
      `search` (with `search_in`), `sort`, `shared` (needs multi_tenant). Checked first.
      """
    end

    tool :update_resource_saved_search,
         Alternera.Mcp.ResourceSearchTools,
         :update_resource_saved_search do
      description "Change a saved resource search you created; only what you pass changes."
    end

    tool :delete_resource_saved_search,
         Alternera.Mcp.ResourceSearchTools,
         :delete_resource_saved_search do
      description "Delete a saved resource search you created."
    end

    tool :run_resource_saved_search,
         Alternera.Mcp.ResourceSearchTools,
         :run_resource_saved_search do
      description """
      Run a saved resource search: its `records` and `count`, in its sort; `limit` (at most 200),
      `offset`. Reads only.
      """
    end

    # Pipeline store tools (spec 062)
    tool :list_stores, Alternera.Mcp.StoreTools, :list_stores do
      description """
      The current tenant's pipeline stores on the proxy instance that answers: each named store's
      entries, bytes, evictions, hits and misses and its settings (lifetime, limits, secret), the
      tenant's totals, and the cache containers' private stores. Stores are written by Store steps
      and Lua store.* and kept in memory on one instance: another instance holds other entries,
      and a restart empties them. Settings are shared by every instance.
      """
    end

    tool :list_store_keys, Alternera.Mcp.StoreTools, :list_store_keys do
      description """
      The keys of one named store on this instance (every instance for a synchronized store,
      the database for a persistent one), oldest first (a persistent store's in key order): each
      key, its size, age and seconds left to live (null: never expires). Page with limit and the
      previous page's next, as after when it is a number or cursor when it is text.
      """
    end

    tool :get_store_entry, Alternera.Mcp.StoreTools, :get_store_entry do
      description """
      One key of a named store on this instance: its value, kind, size and age. A store marked
      secret never returns its value, only that the key exists and its size.
      """
    end

    tool :delete_store_entry, Alternera.Mcp.StoreTools, :delete_store_entry do
      description "Delete one key of a named store on the instance that answers (other instances keep theirs), or everywhere for a synchronized or persistent store."
    end

    tool :clear_store, Alternera.Mcp.StoreTools, :clear_store do
      description "Delete every key of a named store on the instance that answers (other instances keep theirs), or everywhere for a synchronized or persistent store."
    end

    tool :update_store_config, Alternera.Mcp.StoreTools, :update_store_config do
      description """
      Set a named store's settings, shared by every instance: default_ttl_seconds (0 never
      expires), max_entries and max_bytes (when reached, the entries read least recently go
      first), max_value_bytes, secret (values never recorded or shown), description, kind (local:
      each instance keeps its own entries; synchronized: one value per key across the cluster,
      licensed; persistent: in the database, shared and kept through restarts, licensed),
      on_unavailable (for a synchronized store whose owning instance cannot be reached: fail, or
      local to keep the key on this instance meanwhile), when_full (for a persistent store at its
      limits: refuse new keys with store_full, or evict) and read_cache_ms (for a persistent
      store: how long an instance may answer a read from its own copy, default 1000). Only the arguments
      passed change; null sets a limit back to the tenant's default. The tenant's own caps
      (update_tenant_store) bound every store.
      """
    end

    # Admin tools - Auth Profiles
    tool :list_auth_profiles, Alternera.Mcp.AdminTools, :list_auth_profiles do
      description "List host-bound authorization profiles for the current tenant. Secret values are masked."
    end

    tool :get_auth_profile, Alternera.Mcp.AdminTools, :get_auth_profile do
      description "Get an auth profile by ID, including token cache status."
    end

    tool :create_auth_profile, Alternera.Mcp.AdminTools, :create_auth_profile do
      description """
      Create a host-bound authorization profile. Requires tenant_admin role.
      Secrets are write-only: encrypted at rest and masked in the response.
      """
    end

    tool :update_auth_profile, Alternera.Mcp.AdminTools, :update_auth_profile do
      description "Update an auth profile. Only provided fields are changed. Requires tenant_admin role."
    end

    tool :delete_auth_profile, Alternera.Mcp.AdminTools, :delete_auth_profile do
      description "Delete an auth profile. Requires tenant_admin role."
    end

    tool :set_auth_profile_token, Alternera.Mcp.AdminTools, :set_auth_profile_token do
      description """
      Paste a new static token for a profile, replacing the managed current
      token. Only valid for grant_type: static_token. Requires tenant_admin role.
      """
    end

    tool :fetch_auth_profile_token, Alternera.Mcp.AdminTools, :fetch_auth_profile_token do
      description """
      Force a token fetch for a profile now (e.g. verification). Never
      returns the token value itself.
      """
    end

    # Settings tools
    tool :get_tenant_settings, Alternera.Mcp.SettingsTools, :get_tenant_settings do
      description """
      Read all settings for the current tenant, grouped by category.

      Returns settings organized into: basic, masking, recording, protocol,
      retention, rate_limits, pool, storage, monitor, connection_quota, store,
      testing, tree_views, reverse_proxy.
      """
    end

    tool :update_tenant_basic, Alternera.Mcp.SettingsTools, :update_tenant_basic do
      description "Update basic tenant settings: name, disabled."
    end

    tool :update_tenant_masking, Alternera.Mcp.SettingsTools, :update_tenant_masking do
      description """
      Update data masking and redaction settings.
      Fields: mask_headers, mask_query_params, mask_body_patterns,
      allow_filter_on_masked_data, redaction_enabled, redact_headers,
      redact_query_params, redact_body_patterns.
      """
    end

    tool :update_tenant_recording, Alternera.Mcp.SettingsTools, :update_tenant_recording do
      description """
      Update recording mode and host settings.
      Fields: recording_mode, database_outage_policy, spool_full_policy, recorded_hosts, ignored_hosts,
      save_large_payload_to_file_domains, websocket_close_on_recording_stop,
      pipeline_calls_send_traceparent, correlation_header.
      """
    end

    tool :update_tenant_protocol, Alternera.Mcp.SettingsTools, :update_tenant_protocol do
      description """
      Update protocol preferences and SSL settings.
      Includes SSL skip-list via ssl_skip_verification_hostnames.
      Fields: outbound/inbound_protocol_preference, websocket_enabled,
      allowed_inbound/outbound_protocols, protocol_bridging, retry_policy,
      ssl_verification_mode, ssl_skip_verification_hostnames,
      trusted_roots_dropped_policy (inherit or disable; set here it turns
      nothing off at once, set_tenant_trust_options does),
      pipeline_error_detail (none, pipeline or full: what a pipeline
      failure's error answer tells the client).
      """
    end

    tool :update_tenant_retention, Alternera.Mcp.SettingsTools, :update_tenant_retention do
      description """
      Update data retention settings (periods in the tenant's partition
      unit, weeks unless the interval was changed).
      Fields: http_exchanges_retention, websocket_sessions_retention,
      pipeline_executions_retention, test_executions_retention,
      passthrough_stats_retention, certificate_errors_retention,
      performance_metrics_retention, inbound_connections_retention,
      outbound_connections_retention, cleanup_interval_hours and
      compiled_versions_to_keep. Set cleanup_interval_hours to null for
      the installation default.
      Every retention field except http_exchanges_retention, and
      cleanup_interval_hours, need the advanced_retention licensed
      feature; without it a non-default value is dropped, the rest applies
      and http_exchanges_retention drives every table.
      """
    end

    tool :update_tenant_rate_limits,
         Alternera.Mcp.SettingsTools,
         :update_tenant_rate_limits do
      description """
      Update rate limiting configuration.
      Toggle with rate_limit_enabled. Set per-protocol limits
      (rate_limit_http_per_second, etc.). Set a limit to null to remove it.
      Refused without the rate_limiting licensed feature, except to put
      values back to their defaults.
      """
    end

    tool :update_tenant_pool, Alternera.Mcp.SettingsTools, :update_tenant_pool do
      description """
      Update connection pool tuning. Set to null for global defaults.
      Fields: streaming_h1_pool_size, http2_max_connections_per_host,
      http2_busy_threshold, http2_fallback_to_http1, timeouts.
      """
    end

    tool :update_tenant_storage, Alternera.Mcp.SettingsTools, :update_tenant_storage do
      description """
      Update body storage size limits.
      Fields: body_max_size_bytes, websocket_max_body_size_bytes.
      Set to 0 for no limit, null for the global default.
      """
    end

    tool :update_tenant_connection_quota,
         Alternera.Mcp.SettingsTools,
         :update_tenant_connection_quota do
      description """
      Update max concurrent proxy connections. Set to null for unlimited; the minimum is 1.
      """
    end

    tool :update_tenant_reverse_proxy,
         Alternera.Mcp.SettingsTools,
         :update_tenant_reverse_proxy do
      description """
      Update reverse-proxy enablement and per-tenant site limit.
      Fields: reverse_proxy_enabled, max_reverse_sites (checked only when a site is
      created; lowering it below the current count keeps existing sites
      serving and blocks new ones).
      """
    end

    tool :update_tenant_testing, Alternera.Mcp.SettingsTools, :update_tenant_testing do
      description """
      Update auto-mock toggles, test-list organisation, ignore patterns and
      the licensed staleness knobs.
      """
    end

    tool :update_tenant_tree_views, Alternera.Mcp.SettingsTools, :update_tenant_tree_views do
      description """
      Update the default Organize by keys of the Pipelines and Search tree
      views.
      """
    end

    tool :update_tenant_monitor, Alternera.Mcp.SettingsTools, :update_tenant_monitor do
      description """
      Update the monitor row-scan cap. Set to null for the global default.
      """
    end

    tool :update_tenant_triggers,
         Alternera.Mcp.SettingsTools,
         :update_tenant_triggers do
      description """
      Update the pipeline triggers limit: the most trigger runs the tenant
      may have in flight at once (max_trigger_runs, the sum of
      max_parallel over its enabled triggers).
      """
    end

    tool :update_tenant_async,
         Alternera.Mcp.SettingsTools,
         :update_tenant_async do
      description """
      Update the async runs limit: the most runs the tenant's Async steps
      may have in flight at once on one node (max_async_runs). A step that
      finds none free fails with async_full, or is skipped with when_full
      skip.
      """
    end

    tool :update_tenant_store, Alternera.Mcp.SettingsTools, :update_tenant_store do
      description """
      Update the pipeline Store and response cache limits: default time to
      live, entries per store, value size, per-tenant totals, cached body
      size, spill threshold and wait time. Entries are kept in memory on each
      proxy instance and are lost on restart. Set to null for the default.
      """
    end

    # Pipeline compilation tools
    tool :compile_pipelines, Alternera.Mcp.PipelinesTools, :compile_pipelines do
      description """
      Trigger compilation of pipelines for faster evaluation.
      Use get_pipelines_compilation_status to check progress.
      """
    end

    tool :get_pipelines_compilation_status,
         Alternera.Mcp.PipelinesTools,
         :get_pipelines_compilation_status do
      description """
      Get the current pipeline compilation status.
      Returns: status, compiled_at, active_version, available_versions.
      """
    end

    tool :activate_compiled_pipelines,
         Alternera.Mcp.PipelinesTools,
         :activate_compiled_pipelines do
      description """
      Switch the active compiled pipeline version. Set to null for interpreted mode.
      Use get_pipelines_compilation_status to see available_versions.
      """
    end

    tool :deactivate_compiled_pipelines,
         Alternera.Mcp.PipelinesTools,
         :deactivate_compiled_pipelines do
      description "Deactivate compiled pipelines, reverting to interpreted mode."
    end

    # Certificate tools
    tool :list_tenant_certificates,
         Alternera.Mcp.CertificateTools,
         :list_tenant_certificates do
      description "List SSL certificates for the current tenant."
    end

    tool :get_tenant_certificate,
         Alternera.Mcp.CertificateTools,
         :get_tenant_certificate do
      description "Get a specific tenant certificate by ID with full details."
    end

    tool :activate_tenant_certificate,
         Alternera.Mcp.CertificateTools,
         :activate_tenant_certificate do
      description "Activate a tenant SSL certificate."
    end

    tool :deactivate_tenant_certificate,
         Alternera.Mcp.CertificateTools,
         :deactivate_tenant_certificate do
      description "Deactivate a tenant SSL certificate."
    end

    tool :delete_tenant_certificate,
         Alternera.Mcp.CertificateTools,
         :delete_tenant_certificate do
      description "Delete a tenant SSL certificate."
    end

    tool :list_upstream_ca_certs,
         Alternera.Mcp.CertificateTools,
         :list_upstream_ca_certs do
      description "List upstream CA certificates for verifying upstream servers."
    end

    tool :create_upstream_ca_cert,
         Alternera.Mcp.CertificateTools,
         :create_upstream_ca_cert do
      description "Add an upstream CA certificate (PEM format)."
    end

    tool :delete_upstream_ca_cert,
         Alternera.Mcp.CertificateTools,
         :delete_upstream_ca_cert do
      description "Delete an upstream CA certificate."
    end

    tool :list_upstream_client_certs,
         Alternera.Mcp.CertificateTools,
         :list_upstream_client_certs do
      description "List upstream mTLS client certificates for the current tenant."
    end

    tool :create_upstream_client_cert,
         Alternera.Mcp.CertificateTools,
         :create_upstream_client_cert do
      description """
      Upload an upstream mTLS client identity (leaf + optional chain + private
      key, PEM) presented to upstreams matching host_patterns. The key is
      write-only and never returned.
      """
    end

    tool :delete_upstream_client_cert,
         Alternera.Mcp.CertificateTools,
         :delete_upstream_client_cert do
      description "Delete an upstream mTLS client certificate."
    end

    tool :activate_upstream_client_cert,
         Alternera.Mcp.CertificateTools,
         :activate_upstream_client_cert do
      description "Activate an upstream mTLS client certificate."
    end

    tool :deactivate_upstream_client_cert,
         Alternera.Mcp.CertificateTools,
         :deactivate_upstream_client_cert do
      description "Deactivate an upstream mTLS client certificate."
    end

    tool :list_proxy_client_certs,
         Alternera.Mcp.CertificateTools,
         :list_proxy_client_certs do
      description "List proxy-ingress client certificate registrations for the current tenant."
    end

    tool :create_proxy_client_cert,
         Alternera.Mcp.CertificateTools,
         :create_proxy_client_cert do
      description """
      Register a client certificate (public PEM, no key) for cert-based
      authentication on the secure forward-proxy listener, bound to one
      client.
      """
    end

    tool :generate_proxy_client_cert,
         Alternera.Mcp.CertificateTools,
         :generate_proxy_client_cert do
      description """
      Generate a proxy-ingress access certificate (RSA-2048, self-signed)
      bound to one client. The private key is returned once and never
      stored.
      """
    end

    tool :delete_proxy_client_cert,
         Alternera.Mcp.CertificateTools,
         :delete_proxy_client_cert do
      description "Delete a proxy-ingress client certificate registration."
    end

    tool :activate_proxy_client_cert,
         Alternera.Mcp.CertificateTools,
         :activate_proxy_client_cert do
      description "Activate a proxy-ingress client certificate registration."
    end

    tool :deactivate_proxy_client_cert,
         Alternera.Mcp.CertificateTools,
         :deactivate_proxy_client_cert do
      description "Deactivate a proxy-ingress client certificate registration."
    end

    # Reverse-proxy tools (feature 026)
    tool :list_reverse_sites, Alternera.Mcp.ReverseProxyTools, :list_reverse_sites do
      description "List reverse-proxy sites for the current tenant, including claimed hostnames."
    end

    tool :get_reverse_site, Alternera.Mcp.ReverseProxyTools, :get_reverse_site do
      description "Get a specific reverse-proxy site by ID."
    end

    tool :create_reverse_site, Alternera.Mcp.ReverseProxyTools, :create_reverse_site do
      description """
      Create a reverse-proxy site mapping public hostnames to one upstream.
      Hostnames are claimed globally; wildcards like *.example.com are supported.
      """
    end

    tool :update_reverse_site, Alternera.Mcp.ReverseProxyTools, :update_reverse_site do
      description """
      Update a reverse-proxy site. Only provided fields are changed.
      Providing hostnames replaces the full hostname set.
      """
    end

    tool :delete_reverse_site, Alternera.Mcp.ReverseProxyTools, :delete_reverse_site do
      description "Delete a reverse-proxy site."
    end

    tool :list_server_certificates,
         Alternera.Mcp.ReverseProxyTools,
         :list_server_certificates do
      description "List reverse-proxy server certificates (metadata only, never key material)."
    end

    tool :get_server_certificate,
         Alternera.Mcp.ReverseProxyTools,
         :get_server_certificate do
      description "Get a server certificate by ID (metadata only, never key material)."
    end

    tool :upload_server_certificate,
         Alternera.Mcp.ReverseProxyTools,
         :upload_server_certificate do
      description """
      Upload a TLS server certificate for reverse-proxy sites.
      The private key is write-only and never returned. Certificate material
      is immutable — upload a new certificate to rotate.
      """
    end

    tool :generate_server_certificate,
         Alternera.Mcp.ReverseProxyTools,
         :generate_server_certificate do
      description """
      Generate a TLS server certificate by minting it from the tenant's own CA
      (no upload). Requires an active tenant CA. Only clients that already trust
      that CA will accept the result — public hostnames still need an uploaded
      certificate. The private key is never returned.
      """
    end

    tool :delete_server_certificate,
         Alternera.Mcp.ReverseProxyTools,
         :delete_server_certificate do
      description "Delete a server certificate (refused while referenced by a reverse site)."
    end

    # Super admin tools
    # Trusted roots and blocked certificates (SSL.TrustStoreApi)
    tool :list_trusted_roots, Alternera.Mcp.TrustStoreTools, :list_trusted_roots do
      description """
      The roots of the proxy host's store (of the node that answers), which upstream TLS dials verify against in "Verify with trusted roots" mode: each root's status (enabled, disabled, removed), whether it is blocked, and removed_by_mozilla (Mozilla removed it from its root store, with mozilla_removed_in and mozilla_removal_ref); removed_still_trusted counts the removed roots still trusted; and the settings (when Mozilla's list of removed roots was applied, dropped_policy, check schedule, last check). Mozilla's list adds no root. Filter with status and search. Needs a super_admin key. The same as GET /trusted-roots.
      """
    end

    tool :set_trusted_root_status, Alternera.Mcp.TrustStoreTools, :set_trusted_root_status do
      description """
      Set a root of the host's store (or one Mozilla's removed list names) enabled, disabled (not trusted) or removed (hidden, not trusted) for every tenant, by its SHA-256 fingerprint. Applies at once on every node; connections verified under trust that is taken away are retired. Needs a super_admin key. The same as POST /trusted-roots/status.
      """
    end

    tool :set_trusted_roots_options,
         Alternera.Mcp.TrustStoreTools,
         :set_trusted_roots_options do
      description """
      Set dropped_policy (flag: a root Mozilla removed stays trusted and an error notification lists it while it is; disable: it is turned off, with a warning notification; switching to disable turns off the removed roots trusted now) and check_interval (off, daily, weekly or monthly: a scheduled check that applies a changed list of removed roots; anything but off needs the scheduled_trust_updates licence). Needs a super_admin key. The same as PATCH /trusted-roots/options.
      """
    end

    tool :list_blocked_certificates,
         Alternera.Mcp.TrustStoreTools,
         :list_blocked_certificates do
      description """
      The certificates blocked for every tenant, newest first, with their ids. Needs a super_admin key. The same as GET /trusted-roots/blocked.
      """
    end

    tool :block_certificate, Alternera.Mcp.TrustStoreTools, :block_certificate do
      description """
      Block a certificate for every tenant: it is refused wherever it stands in an upstream's chain (root, intermediate or the server's own), in both verifying modes, including chains ending at a tenant's custom CA. certificate is a PEM certificate or its SHA-256 fingerprint. Applies at once. Needs a super_admin key. The same as POST /trusted-roots/blocked.
      """
    end

    tool :unblock_certificate, Alternera.Mcp.TrustStoreTools, :unblock_certificate do
      description """
      Take an entry off the installation's blocklist, by the id list_blocked_certificates gives. Needs a super_admin key. The same as DELETE /trusted-roots/blocked/:id.
      """
    end

    tool :review_removed_roots, Alternera.Mcp.TrustStoreTools, :review_removed_roots do
      description """
      Decide about roots Mozilla removed, chosen one by one by SHA-256 fingerprint: decision disable turns them off for every tenant (connections verified under them are retired); keep keeps trusting them and stops flagging them (kept_trusted in list_trusted_roots; the mark goes when Mozilla's list stops naming the root). Every fingerprint must name a root Mozilla's list removed. changed lists the roots changed. Needs a super_admin key. The same as POST /trusted-roots/review.
      """
    end

    tool :check_trusted_roots_update,
         Alternera.Mcp.TrustStoreTools,
         :check_trusted_roots_update do
      description """
      Download Mozilla's list of removed roots (from the CCADB) and compare it with what is marked: removed, the roots it newly names (with removed_in, removal_ref and trusted: whether dials here trust each now); restored, the fingerprints it no longer names; total; and its sha256. Only removals matter: a root Mozilla adds is never reported. Nothing is written. Needs a super_admin key. The same as POST /trusted-roots/check-update.
      """
    end

    tool :apply_trusted_roots_update,
         Alternera.Mcp.TrustStoreTools,
         :apply_trusted_roots_update do
      description """
      Apply Mozilla's list of removed roots. It adds no root: the roots it names are marked removed_by_mozilla, then flagged or turned off as dropped_policy says (disabled lists the ones turned off for every tenant, tenants_disabled those turned off for a tenant whose own policy is disable); every decision is kept. Pass the sha256 check_trusted_roots_update answered; it is refused when the list has changed since. Needs a super_admin key. The same as POST /trusted-roots/apply-update.
      """
    end

    tool :get_tenant_trust, Alternera.Mcp.TrustStoreTools, :get_tenant_trust do
      description """
      This tenant's trust: every root of the host's store with trusted true or false and, when false, off_reason (turned_off_for_every_tenant, blocked_for_every_tenant, blocked_for_this_tenant, turned_off_for_this_tenant), and removed_by_mozilla; removed_still_trusted counts the removed roots this tenant still trusts; dropped_policy (the tenant's: inherit or disable) and installation_dropped_policy; the tenant's blocklist; and the installation's, read-only. The same as GET /tenants/:tenant_id/trusted-roots.
      """
    end

    tool :set_tenant_root_trusted, Alternera.Mcp.TrustStoreTools, :set_tenant_root_trusted do
      description """
      Turn a root of the installation's list off (trusted false) or back on (trusted true) for this tenant alone, by its SHA-256 fingerprint. A root turned off or blocked for every tenant, or blocked for this tenant, is refused: undo that where it was made. Applies at once. Needs tenant_admin. The same as POST /tenants/:tenant_id/trusted-roots/trust.
      """
    end

    tool :set_tenant_trust_options,
         Alternera.Mcp.TrustStoreTools,
         :set_tenant_trust_options do
      description """
      Set what happens, for this tenant, to a root Mozilla removed: dropped_policy inherit (as the installation: flagged or turned off for every tenant) or disable (turned off for this tenant, with a warning notification; switching to it turns off the removed roots this tenant trusts now). Going back to inherit turns nothing back on. Applies at once. Needs tenant_admin. The same as PATCH /tenants/:tenant_id/trusted-roots/options.
      """
    end

    tool :block_certificate_for_tenant,
         Alternera.Mcp.TrustStoreTools,
         :block_certificate_for_tenant do
      description """
      Block a certificate for this tenant alone, wherever it stands in its upstream chains, in both verifying modes. certificate is a PEM certificate or its SHA-256 fingerprint. Applies at once. Needs tenant_admin. The same as POST /tenants/:tenant_id/trusted-roots/blocked.
      """
    end

    tool :unblock_certificate_for_tenant,
         Alternera.Mcp.TrustStoreTools,
         :unblock_certificate_for_tenant do
      description """
      Take an entry off this tenant's blocklist, by the id get_tenant_trust gives. Needs tenant_admin. The same as DELETE /tenants/:tenant_id/trusted-roots/blocked/:id.
      """
    end

    tool :list_tenants, Alternera.Mcp.CertificateTools, :list_tenants do
      description "List all tenants. Requires super_admin role."
    end

    tool :create_tenant, Alternera.Mcp.CertificateTools, :create_tenant do
      description "Create a new tenant. Requires super_admin role."
    end

    tool :delete_tenant, Alternera.Mcp.CertificateTools, :delete_tenant do
      description "Delete a tenant (super_admin). Refused unless the tenant is disabled, has no other members, and its content and credentials were removed first — the error lists what remains; clients and recorded traffic go with the tenant."
    end

    # Observability tools
    tool :search_websocket_sessions,
         Alternera.Mcp.ObservabilityTools,
         :search_websocket_sessions do
      description "Search WebSocket sessions. Requires date range or session_id. Supports url, status, upstream_host filters."
    end

    tool :search_websocket_messages,
         Alternera.Mcp.ObservabilityTools,
         :search_websocket_messages do
      description "Search WebSocket messages. Requires date range or message id. Supports payload, direction, message_type, size_min/size_max filters."
    end

    tool :search_pipeline_executions,
         Alternera.Mcp.ObservabilityTools,
         :search_pipeline_executions do
      description "Search pipeline execution history. Requires date range, execution_id, or pipeline_id. Supports method, url filters."
    end

    tool :search_certificate_errors,
         Alternera.Mcp.ObservabilityTools,
         :search_certificate_errors do
      description "Search SSL/TLS certificate errors. Requires date range or error_id. Supports host, direction, message, error_type filters."
    end

    tool :get_passthrough_stats, Alternera.Mcp.ObservabilityTools, :get_passthrough_stats do
      description "Get passthrough traffic stats by host. Requires date range or hours."
    end

    tool :search_inbound_connections,
         Alternera.Mcp.ObservabilityTools,
         :search_inbound_connections do
      description "Search inbound proxy connections. Requires date range or connection_id. Supports host, status, connection_type, client_ip filters."
    end

    tool :search_outbound_connections,
         Alternera.Mcp.ObservabilityTools,
         :search_outbound_connections do
      description "Search outbound proxy connections. Requires date range or connection_id. Supports host, status, pool_type, connection_type filters."
    end

    tool :list_notifications, Alternera.Mcp.ObservabilityTools, :list_notifications do
      description "List pending notifications for the current tenant."
    end

    tool :acknowledge_notification,
         Alternera.Mcp.ObservabilityTools,
         :acknowledge_notification do
      description "Acknowledge a notification by ID."
    end

    # Saved-search tools
    tool :describe_search_fields,
         Alternera.Mcp.SavedSearchTools,
         :describe_search_fields do
      description """
      The fields, operators and value shapes a saved search's condition tree may use. Call it with a
      search_type before create_saved_search or update_saved_search: it lists every field of that
      type with its label, type, operators, allowed values (for enums) and the shape of the value
      each operator takes, plus the default field and the shape of the tree. Without search_type it
      lists the search types (http, websocket_sessions, websocket_messages, inbound_connections,
      outbound_connections, ssl_errors, pipeline_executions).
      """
    end

    tool :list_saved_searches, Alternera.Mcp.SavedSearchTools, :list_saved_searches do
      description """
      List the saved searches of the current tenant that you may read: your own and the ones
      shared with the tenant, newest update first. Returns id, name, description, search_type,
      shared, owned_by_me, condition_count and updated_at; use get_saved_search for the query.
      """
    end

    tool :get_saved_search, Alternera.Mcp.SavedSearchTools, :get_saved_search do
      description """
      One saved search with its condition tree (query) and search_url, a /search link that opens
      the search on the Search page.
      """
    end

    tool :create_saved_search, Alternera.Mcp.SavedSearchTools, :create_saved_search do
      description """
      Create a saved search for the Search page. Call describe_search_fields for the search_type
      first: the query is checked against that type's fields, each field's operators and the shape
      of each value, and every problem is returned with its path.

      The query is a condition tree. A group has a required combinator ("and" or "or"), optional
      "not" and "enabled" flags, a list of conditions and a list of nested groups; a condition has
      field, operator, value and optionally "enabled". Example:

        {"combinator": "and",
         "conditions": [{"field": "url", "operator": "contains", "value": "/api/"}],
         "groups": [{"combinator": "or",
                     "conditions": [{"field": "status_code", "operator": "gte", "value": 500},
                                    {"field": "method", "operator": "eq", "value": "DELETE"}]}]}

      The search belongs to you; shared: true shares it with the tenant and needs the
      multi_tenant feature. A saved search holds no time range: run_saved_search takes one.
      """
    end

    tool :update_saved_search, Alternera.Mcp.SavedSearchTools, :update_saved_search do
      description """
      Change a saved search you created: name, description, search_type, query (replaces the whole
      tree, same shape as create_saved_search) or shared. Only the arguments you pass change. A
      new query or search_type is validated against the type's fields. Only the creator can
      change a search, shared or not.
      """
    end

    tool :delete_saved_search, Alternera.Mcp.SavedSearchTools, :delete_saved_search do
      description """
      Delete a saved search. Only the creator can delete it, shared or not.
      """
    end

    tool :run_saved_search, Alternera.Mcp.SavedSearchTools, :run_saved_search do
      description """
      Run a saved search and return the matching rows whole, in the shape of the search tool for its
      type (search_http_proxy_logs with detail, search_websocket_sessions, search_websocket_messages,
      search_inbound_connections, search_outbound_connections or search_certificate_errors) and
      masked the same way.

      A saved search holds no time range, so one is REQUIRED here: date_from (ISO 8601, with an
      optional date_to) or hours. limit defaults to 100, at most 1000. Newest first.
      """
    end

    # Observatory tools - System Tests
    tool :list_system_test_files,
         Alternera.Mcp.ObservatoryTools,
         :list_system_test_files do
      description "List available system test files."
    end

    tool :run_system_tests, Alternera.Mcp.ObservatoryTools, :run_system_tests do
      description "Run system tests: all, failed, or specific files. Returns run_id to poll."
    end

    # Observatory tools - Conformance Suites
    tool :list_conformance_suites,
         Alternera.Mcp.ObservatoryTools,
         :list_conformance_suites do
      description "List protocol-conformance suites (h2spec, …) the Observatory can run."
    end

    tool :run_conformance_tests, Alternera.Mcp.ObservatoryTools, :run_conformance_tests do
      description "Run a protocol-conformance suite (default h2spec) against the local target; results are per-case with a diff vs the previous run."
    end

    # Observatory tools - Download verification (037)
    tool :run_download_test, Alternera.Mcp.ObservatoryTools, :run_download_test do
      description "Run Maven large-file download verification (http1|http2|both): resolves a large dependency tree direct and through the proxy, then SHA-256 compares every artifact."
    end

    # Observatory tools - Load Tests

    # Simulated traffic (`Mcp.SimulationTools`).
    tool :list_simulations, Alternera.Mcp.SimulationTools, :list_simulations do
      description """
      Simulations (Tests → Simulations) send saved requests at a steady rate or
      play recorded traffic again: what each sends, for how long, its last run.
      """
    end

    tool :get_simulation, Alternera.Mcp.SimulationTools, :get_simulation do
      description """
      One simulation: the requests it sends, the rules for what answers, why
      it cannot start, and calls nothing would answer.
      A mock that is off still answers the simulations that choose it.
      """
    end

    tool :list_saved_requests, Alternera.Mcp.SimulationTools, :list_saved_requests do
      description """
      The requests saved in Replay, for a simulation to send: name, method and
      host. Never their path, headers or body.
      """
    end

    tool :save_simulation, Alternera.Mcp.SimulationTools, :save_simulation do
      description """
      Create or change a simulation. Starts nothing. Take the rate and the
      length from the user; ask when they gave none.
      """
    end

    tool :start_simulation, Alternera.Mcp.SimulationTools, :start_simulation do
      description """
      Start a run: real requests go through the proxy at the saved rate. Only
      when the user asks for a run; they confirm each time. Answers the run id
      at once, for get_simulation_run.
      """
    end

    tool :stop_simulation_run, Alternera.Mcp.SimulationTools, :stop_simulation_run do
      description "Stop a simulation's run at once."
    end

    tool :list_simulation_runs, Alternera.Mcp.SimulationTools, :list_simulation_runs do
      description "A simulation's runs, newest first: status, sent, failed. Times are UTC."
    end

    tool :get_simulation_run, Alternera.Mcp.SimulationTools, :get_simulation_run do
      description """
      A run's result: how it ended, and for each row what failed and why, and
      the calls it led to with what answered. The counts are whole; for single
      exchanges filter search_http_proxy_logs with simulation.
      """
    end

    tool :list_load_test_options,
         Alternera.Mcp.ObservatoryTools,
         :list_load_test_options do
      description "List available load test protocols, scenarios, payloads, and warmup options."
    end

    tool :run_load_test, Alternera.Mcp.ObservatoryTools, :run_load_test do
      description "Observatory load test of the proxy itself. Not a simulation: that is start_simulation."
    end

    # Observatory tools - Targets & Schedules (027)
    tool :list_observatory_targets, Alternera.Mcp.ObservatoryTools, :list_targets do
      description "List Observatory test targets (names usable as the run tools' target argument; no key material)."
    end

    tool :list_observatory_schedules, Alternera.Mcp.ObservatoryTools, :list_schedules do
      description "List Observatory DB-driven test schedules (cron, type, target, last run)."
    end

    # Observatory tools - Run History & Results
    tool :list_test_runs, Alternera.Mcp.ObservatoryTools, :list_test_runs do
      description "Observatory runs only (system, load, conformance, download). A simulation's runs are in list_simulation_runs."
    end

    tool :get_test_run, Alternera.Mcp.ObservatoryTools, :get_test_run do
      description "Get full test run details including results (system) or metrics (load)."
    end

    tool :get_test_run_failures,
         Alternera.Mcp.ObservatoryTools,
         :get_test_run_failures do
      description "Get failures/errors for a test run with error messages and stacktraces."
    end

    tool :get_test_run_metrics,
         Alternera.Mcp.ObservatoryTools,
         :get_test_run_metrics do
      description "Get performance metrics for a load test run, grouped by scenario."
    end

    # Metrics & Storage tools
    tool :get_pool_stats, Alternera.Mcp.MetricsTools, :get_pool_stats do
      description "Get HTTP connection pool statistics (HTTP/1 and HTTP/2 pools)."
    end

    tool :get_system_memory, Alternera.Mcp.MetricsTools, :get_system_memory do
      description "Get system memory usage (free, used, total) with percentages."
    end

    tool :get_stream_budget, Alternera.Mcp.MetricsTools, :get_stream_budget do
      description "Get HTTP/2 stream budget configuration and limits."
    end

    tool :get_partition_stats, Alternera.Mcp.MetricsTools, :get_partition_stats do
      description "Get estimated row counts per data table for the current tenant."
    end

    tool :trigger_data_cleanup, Alternera.Mcp.MetricsTools, :trigger_data_cleanup do
      description "Apply retention now for the current tenant: drop expired partitions, remove old notifications, old compiled versions and the expired versions of deleted pipelines, mocks and spies. One at a time per tenant."
    end

    # Session tools
    tool :list_my_tenants, Alternera.Mcp.SessionTools, :list_my_tenants do
      description """
      List the tenants accessible to the current API key.

      Returns tenant IDs, names, and your role in each. Use tenant IDs from this
      list when calling switch_tenant to change the active tenant context.
      """
    end

    tool :get_current_tenant, Alternera.Mcp.SessionTools, :get_current_tenant do
      description """
      Get the active tenant for the current MCP session.

      Returns the tenant ID, name, and your role. For tenant-scoped keys the
      active tenant is always the key's own tenant.
      """
    end

    tool :switch_tenant, Alternera.Mcp.SessionTools, :switch_tenant do
      description """
      Switch the active tenant for the current MCP session.

      Call list_my_tenants first to discover available tenant IDs and your role.
      Subsequent tool calls in this session will operate in the context of the
      selected tenant.

      Parameters:
      - tenant_id: UUID of the tenant to switch to (from list_my_tenants)
      """
    end

    # Version History & Export/Import tools
    tool :list_test_versions, Alternera.Mcp.VersionTools, :list_test_versions do
      description "List version history for a test. Shows what changed, when, and by whom."
    end

    tool :list_pipeline_versions, Alternera.Mcp.VersionTools, :list_pipeline_versions do
      description "List version history for a pipeline."
    end

    tool :list_schema_versions, Alternera.Mcp.VersionTools, :list_schema_versions do
      description "List version history for a registry schema: each save with its revision, when and by whom."
    end

    tool :list_api_definition_versions,
         Alternera.Mcp.VersionTools,
         :list_api_definition_versions do
      description "List version history for an API definition: each save with its revision, when and by whom."
    end

    tool :list_settings_versions, Alternera.Mcp.VersionTools, :list_settings_versions do
      description "List version history for the current tenant's settings."
    end

    tool :compare_versions, Alternera.Mcp.VersionTools, :compare_versions do
      description "Compare two version records and return their diff; resource_type names their kind."
    end

    tool :export_test, Alternera.Mcp.VersionTools, :export_test do
      description "Export a single test as YAML."
    end

    tool :export_record, Alternera.Mcp.VersionTools, :export_record do
      description "Export one recipe, schema, API definition, spec, request, system or person."
    end

    tool :export_pipeline, Alternera.Mcp.VersionTools, :export_pipeline do
      description "Export a single pipeline as YAML."
    end

    tool :export_settings, Alternera.Mcp.VersionTools, :export_settings do
      description "Export the current tenant's settings as YAML."
    end

    tool :export_all, Alternera.Mcp.VersionTools, :export_all do
      description "Export all tests, pipelines, and settings as a ZIP archive."
    end

    tool :import_validate, Alternera.Mcp.VersionTools, :import_validate do
      description "Validate an import file and return a preview of what will be created/updated."
    end

    tool :import_apply, Alternera.Mcp.VersionTools, :import_apply do
      description "Apply an import from a file. Mode: create_only, update_existing, or overwrite_all."
    end

    # User guide tools
    tool :list_user_docs, Alternera.Mcp.UserGuideTools, :list_user_docs do
      description """
      List the pages of the in-app user guide (/docs): slug, title, guide group (e.g.
      "Traffic control") and a one-line summary; group narrows the list to one group. Read
      the guide before answering how the proxy or one of its screens works. A page with
      licensed set describes a feature that needs a licence.
      """
    end

    tool :get_user_doc, Alternera.Mcp.UserGuideTools, :get_user_doc do
      description """
      Read one page of the user guide as Markdown, or only one heading's section of it
      (section = the heading's anchor or text). A long page is cut at whole sections:
      truncated is true and omitted_sections names the anchors to ask for next. A first
      section too long on its own is clipped: clipped names it (anchor nil = the
      introduction) with omitted_chars, and the same call with offset = clipped.next_offset
      reads on from there. headings
      lists the page's h2/h3 (gated = needs a licence). A link to other-page.md#anchor is
      another page (slug other-page, section anchor); an app:/... link opens that screen
      of the application.
      """
    end

    tool :search_user_docs, Alternera.Mcp.UserGuideTools, :search_user_docs do
      description """
      Search the user guide for pages and headings that match the query, best first, each
      with a snippet. Read a hit with get_user_doc (slug, section = section_anchor).
      """
    end

    tool :assistant_permission, Alternera.Mcp.AssistantTools, :assistant_permission do
      description """
      The assistant's permission prompt: asks the user in the sidebar whether the
      coding agent may run a tool. Only the assistant's own key may call it.
      """
    end

    tool :propose_form_values, Alternera.Mcp.AssistantTools, :propose_form_values do
      description """
      Prepare a change to one of the tenant's settings forms for the user to check
      and save in the form itself. Nothing is saved. Only the assistant's own key
      may call it.
      """
    end

    tool :propose_picture, Alternera.Mcp.AssistantTools, :propose_picture do
      description """
      Prepare a system's or person's picture (initials, icon, colour, or an attached
      image) for the user to save in its dialog. Nothing is saved.
      """
    end

    # The tools plugins add (`Plugin.Provisional.Tools`), one per action of
    # `Mcp.PluginTools`, described by the plugin.
    for plugin_tool <- Alternera.Pipelines.PluginTools.all() do
      tool plugin_tool.name, Alternera.Mcp.PluginTools, plugin_tool.name do
        description plugin_tool.description
      end
    end
  end

  resources do
    resource Alternera.Mcp.ProxyTools
    resource Alternera.Mcp.TestingTools
    resource Alternera.Mcp.TestExploreTools
    resource Alternera.Mcp.TestRefactorTools
    resource Alternera.Mcp.PipelinesTools
    resource Alternera.Mcp.PipelineExploreTools
    resource Alternera.Mcp.PipelinePerformanceTools
    resource Alternera.Mcp.FlowCompareTools
    resource Alternera.Mcp.MigrationTools
    resource Alternera.Mcp.SimulationTools
    resource Alternera.Mcp.PipelineRefactorTools
    resource Alternera.Mcp.EditingTools
    resource Alternera.Mcp.ReviewTools
    resource Alternera.Mcp.SessionTools
    resource Alternera.Mcp.SettingsTools
    resource Alternera.Mcp.AdminTools
    resource Alternera.Mcp.UsagePlanTools
    resource Alternera.Mcp.SystemTools
    resource Alternera.Mcp.PeopleTools
    resource Alternera.Mcp.SpecTools
    resource Alternera.Mcp.IntakeTools
    resource Alternera.Mcp.ConversationTools
    resource Alternera.Mcp.WorkTools
    resource Alternera.Mcp.AlertTools
    resource Alternera.Mcp.SchemaTools
    resource Alternera.Mcp.ApiDefinitionTools
    resource Alternera.Mcp.ApiExampleTools
    resource Alternera.Mcp.TriggerTools
    resource Alternera.Mcp.ObservabilityTools
    resource Alternera.Mcp.SavedSearchTools
    resource Alternera.Mcp.StoreTools
    resource Alternera.Mcp.ResourceTools
    resource Alternera.Mcp.ResourceSearchTools
    resource Alternera.Mcp.CertificateTools
    resource Alternera.Mcp.TrustStoreTools
    resource Alternera.Mcp.ReverseProxyTools
    resource Alternera.Mcp.ObservatoryTools
    resource Alternera.Mcp.MetricsTools
    resource Alternera.Mcp.VersionTools
    resource Alternera.Mcp.AssistantTools
    resource Alternera.Mcp.UserGuideTools
    resource Alternera.Mcp.PluginTools
  end
end
