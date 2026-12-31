defmodule Alternera.Assistant.ContextBudget do
  @moduledoc """
  What the assistant makes a model read before the user's first word, as
  budgets in bytes of JSON as an API backend sends it (about four bytes
  make a token of this text; `docs/design/LOCAL_AI_ASSISTANT_RESEARCH.md`).

  `test/alternera/assistant/context_budget_test.exs` holds the
  assistant to them, and the tenant page's Context view
  (`Mcp.ContextReport`) shows each beside the part it limits. They
  are a ratchet: today's size and a little room. When a change makes
  something smaller, lower its budget in the same change so the saving
  stays. Raise one only on purpose, saying why in the commit.
  """

  @budgets %{
    # 168: save_recipe, the tenant-recipes step of the context work (the assistant
    # saves a tenant recipe behind a card); list_recipes and delete_recipe
    # stay off its list. 170 and 206: grep_pipelines and
    # find_pipeline_references, which answer a question about every
    # pipeline in one call where list_pipelines and a read of each took
    # up to 24 (`docs/PIPELINE_QUERY_RESEARCH.md`). 171 and 207:
    # lint_pipelines and the four change-set tools in, the four JSON
    # pipeline tools (get_pipeline, create_pipeline, update_pipeline,
    # validate_pipeline) out, the text tools doing their work. 173 and
    # 209: extract_pipeline and inline_pipeline, which build a change set
    # an agent otherwise writes by hand across two pipelines and their
    # mocks. 210 at masked: create_pipeline_tests_from_traffic, which saves
    # a test from a recorded exchange (recorded values: masked and up) for
    # each untested pipeline, where an agent read and saved them one by one.
    # 176 and 213: explain_exchange_performance, get_pipeline_performance
    # and find_costly_exchanges, which say which step costs the time and
    # reductions; the execution tools give one total per exchange. 183
    # and 221: the tests' explore and change-set tools (grep_tests,
    # find_test_references, lint_tests, check_test_changes,
    # rename_in_tests, replace_in_tests, save_test_changes, and at masked
    # replay_test_changes), which answer a question about, or change,
    # every mock and spy in one call where list_tests and a get_test or
    # update_test of each took one call per test. 185 and 223:
    # camel_check_route and camel_describe_host, the Camel plugin's tools
    # (`Plugin.Provisional.Tools`), offered only where it is installed (the
    # test suite installs it), which check a route written in a step and
    # say what a host and its databases offer one, where an agent otherwise
    # saved the pipeline to read the check and guessed at table names;
    # about 1,350 bytes. 199 and 237 on 2026-11-16: the schema registry
    # and API definition tools (list, get, versions, save and delete of
    # each, the drift report, generate, import, add a pipeline), which
    # the Schemas and APIs tabs had and the assistant did not; about
    # 7,100 bytes. Their lists read no bodies and their drift report
    # names agreeing facts without their values. 201 and 239 on
    # 2026-11-16: list_api_definition_releases and release_api_definition,
    # since a pipeline release refuses a step linked to an unreleased
    # definition and the agent otherwise cannot release one; about 800
    # bytes, with the version argument of create_pipeline_release. 204
    # and 242 on 2026-11-17: get_, check_ and apply_api_definition_drift_
    # fixes, the Fix drifts wizard's fixes, where the agent otherwise
    # rewrote the document and the pipelines by hand from the drift
    # report; about 1,150 bytes. 244 at masked on 2026-11-17:
    # infer_api_definition and check_api_definition_traffic, the APIs
    # tab's From traffic and the Drift tab's Check traffic (recorded
    # traffic: masked and up), where the agent otherwise searched the
    # exchanges and wrote the document, or matched them to operations, by
    # hand; about 1,000 bytes, with their descriptions cut to the minimum.
    # 205 and 245 on 2026-11-17: get_pipeline_responses, what a pipeline,
    # its wrappers and the proxy may answer, which the editor's Possible
    # responses list shows and the agent otherwise worked out from every
    # outer pipeline's text and the sites' settings; about 500 bytes.
    # 206 and 246 on 2026-11-17: set_pipeline_release_control, the
    # Releases tab's switches then, so a tenant a script or an agent builds
    # can end under release control;
    # about 500 bytes. 207 and 247 on 2026-11-18: format_yaml, the
    # schema and API definition editors' Format button, so a schema or a
    # document the agent writes is saved laid out as a person's Format
    # would leave it; about 250 bytes, with its descriptions cut to the
    # minimum. 160,600 and 198,150 on 2026-11-18: create_reverse_site and
    # update_reverse_site's upstream_pool_size and upstream_http2_connections,
    # the connections a site keeps to its own upstream, which a site an
    # agent builds otherwise leaves at the defaults; about 300 bytes, with
    # their descriptions cut to the minimum. 162,200 and 199,750, 211 and
    # 251 on 2026-11-19: list_api_examples, get_api_example,
    # save_api_example and delete_api_example, a definition's Examples
    # sub-tab, and the example keys in get_api_definition, so an agent can
    # write the request-and-response scenarios Try sends and Serve API
    # answers with; about 1,600 bytes, with their descriptions cut to the
    # minimum. 162,500 and 200,050, 212 and 252 on 2026-11-19:
    # generate_api_example, the text a new example's tab starts from (made
    # from the operation's schemas), so an agent writes an example that
    # fits rather than reading every schema the operation refers to; about
    # 300 bytes. masked 200,100 on 2026-11-19: the staleness argument of
    # update_pipeline_test (#785) and generate_api_example (#786) were each
    # measured without the other and merged together 50 bytes over.
    # 162,750 and 200,300, 213 and 253 on 2026-11-23:
    # make_api_definition_version_active, the APIs tab's Make active,
    # since a pipeline release refuses a step that names an API with no
    # Active version and the agent otherwise cannot set one; about 250
    # bytes, with its descriptions cut to the minimum.
    # 166,000 and 203,500, 219 and 259 on 2026-11-24: the six resource
    # tools of spec 069 (list_resources,
    # query/get/create/update/delete_resource_record), so the assistant reads
    # and edits a tenant's reference data; about 3,200 bytes with their
    # descriptions cut to the minimum, listed only where a resource package
    # is installed.
    # 166,650/220 and 204,200/260 on 2026-11-24: list_resource_changes, so
    # the assistant answers what changed in a resource's records and who
    # changed it, from the history the Resources page shows; about 600
    # bytes.
    # 221 and 261 on 2026-11-26: run_resource_calculation, a resource's
    # read-only actions (currency and unit conversion), so the assistant
    # converts at the tenant's own rates and units instead of guessing;
    # about 625 bytes: 167,300 and 204,850.
    # 167,600 and 205,150 on 2026-12-03: list_reverse_sites says the
    # tenant's own switch decides whether any site is served (an agent read
    # `enabled: true` on a site that answered 421), and the protocol
    # settings arguments list the values they take; about 280 bytes.
    # 170,450 and 208,100, 227 and 267 on 2026-12-10: the Resources page's
    # search over MCP, query_resource_records' `query` and `search`
    # arguments and the resource saved-search tools
    # (describe_resource_search_fields, list/get/create/update/delete/run
    # _resource_saved_search), so the assistant runs and saves the page's
    # and/or/not searches; about 2,800 bytes, listed only where a resource
    # package is installed.
    # 174,750 and 213,150, 237 and 279 on 2026-12-12: the system
    # registry's tools (spec 070), ten at config_only
    # (list/get/create/update/delete_system,
    # add/update/delete_system_endpoint, dismiss_hosts, restore_hosts) and
    # get_system_traffic and list_unassigned_hosts at masked, so the
    # assistant names systems from the hosts traffic reached; about 4,300
    # and 5,000 bytes with their descriptions cut to the minimum.
    # 180,250 and 218,650, 251 and 293 on 2026-12-12: intake's fourteen
    # tools (spec 071, FR-020) at config_only, list/get/save/archive/copy
    # _intake_type and list/get/start/update/submit_request,
    # change_request_status, assign_request, link_request and unlink_request, so
    # the assistant fills in a draft from pasted text, reads an intake as a
    # brief and links what it built to it; about 5,300 bytes (180,060 and
    # 218,464 measured) with their descriptions cut to the minimum.
    # 184,450 and 222,850, 257 and 299 on 2026-12-12: the people tools
    # (plan 072 phase 2) at config_only, list/get/create/update/delete
    # _person and set_person_part, so the assistant names who decides
    # about a system and who is told; about 4,000 bytes (184,261 and
    # 222,665 measured). 2026-12-12: the request page's fields on
    # update_request (description, systems, flows, data rows) and the
    # brief format of get_request, about 330 bytes (184,780 and 223,184).
    # 188,150 and 226,550, 263 and 305 on 2026-12-12: the conversation
    # tools (plan 072 phase 4) at config_only, list_messages, add_message,
    # suggest_answers, list_files, read_file and write_page, so the
    # assistant reads what was said about a request and suggests the
    # answers a mail changes; about 3,000 bytes (187,963 and 226,367
    # measured).
    # 191,600 and 230,000, 269 and 311 on 2026-12-12: the work tools (plan
    # 072 phase 5) at config_only, list_tasks, add_task, update_task,
    # start_task, finish_task and plan_request, so the assistant keeps the
    # one task list, works the tasks given to it with its time counted,
    # and writes the builder's plan; about 3,300 bytes (191,405 and
    # 229,809 measured).
    # 194,200 and 232,600, 274 and 316 on 2026-12-12: the alert tools (plan
    # 072 phase 6) at config_only, list_alerts, get_alert, raise_alert,
    # update_alert and alert_rules, so the assistant reads and works an
    # alert it is asked to look into; about 2,560 bytes (193,971 and
    # 232,375 measured).
    # 196,400 and 234,800, 277 and 319 on 2026-12-12: the Solved before
    # tools (plan 072 phase 7) at config_only, search_solved_before,
    # get_solved_before and draft_solved_before, so the assistant finds what
    # ended an alert before and drafts what was learned for a person to
    # check; about 2,200 bytes (196,172 and 234,576 measured).
    # 199,200 and 237,600, 279 and 321 on 2026-12-13: alert_rules takes
    # every number of a rule, the systems that differ, who is told, urgency
    # and quiet hours, and own_alert_rules and save_own_alert_rule list and
    # write a tenant's own rules on the calls to a system; about 2,810
    # bytes (198,978 and 237,382 measured).
    # 199,800 and 238,200 on 2026-12-13: an own rule is on the calls to or
    # from one thing (save_own_alert_rule's scope and ref) and can count
    # only the calls one pipeline made (made_by); about 550 bytes (199,529
    # and 237,933 measured).
    # 199,950 and 238,350 on 2026-12-16: save_api_definition's
    # access_check and scope_holders, who may call each of an API's
    # operations (`ApiDefinitions.Access`), with their descriptions cut to
    # the minimum; about 350 bytes (199,878 and 238,282 measured locally,
    # 199,925 and 238,330 in CI on the same commit).
    # 201,200 and 239,600 on 2026-12-20: a request that keeps changing,
    # list_request_versions (the versions, coming changes and the draft
    # change), a suggestion's starts_on, and update_request writing the
    # draft change after the first submit, with descriptions cut to the
    # minimum; about 1,000 bytes (200,940 and 239,345 measured).
    # (On 2026-12-23 the draft change went: update_request writes at once
    # with starts_on and why, list_request_versions became
    # list_request_changes, and save_request_change and
    # discard_request_change are gone.)
    # 201,600 and 240,000 on 2026-12-20: add_task and update_task take a
    # task's priority, estimate, steps and what it waits on, and
    # update_task a comment, with the descriptions cut to the minimum;
    # about 325 bytes (201,525 and 239,930 measured).
    # 201,950 and 240,350 on 2026-12-20: create_reverse_site's and
    # update_reverse_site's key_exchange_client, a site's own client key
    # exchange setting in one argument with its description cut to the
    # minimum; about 340 bytes.
    # 202,850 and 241,250, 280 and 322 on 2026-12-21: propose_picture,
    # the assistant's own tool that prepares a system's or a person's
    # picture for the user to save in its dialog (`Mcp.PictureProposal`);
    # the user's browser crops an attached image, so the assistant has no
    # other way to set one. Seven short arguments, about 800 bytes
    # (202,749 and 241,154 measured).
    # 204,550 and 242,950, 282 and 324 on 2026-12-23:
    # list_pipeline_changes, link_pipeline_change and
    # unlink_pipeline_change, the pipeline revisions made for a task
    # (`Work.PipelineChange`), and plan_request's hand-over message and
    # the assistant's mark on its checks; about 1,600 bytes (204,446 and
    # 242,851 measured).
    # 209,300 and 247,700, 292 and 334 on 2026-12-24: the ten spec tools
    # (`Mcp.SpecTools`) at config_only, list_specs, get_spec, save_spec,
    # save_spec_scenario, remove_spec_scenario, ask_about_spec_scenario, link_spec,
    # unlink_spec, link_scenario_test and unlink_scenario_test, so the
    # assistant reads what a pipeline must keep doing, drafts a spec, asks
    # a scenario's question and links the tests that prove it; about 4,730
    # bytes (209,174 and 247,579 measured), save_spec's description saying
    # what a document keeps and what replace deletes.
    # 210,000 and 248,400, 294 and 336 on 2026-12-24: get_spec_history
    # and undo_spec_change at config_only (what changed on a spec, who
    # and when, and putting one entry back), and the spec tools saying
    # topic for what their arguments call heading; about 770 bytes
    # (209,942 and 248,347 measured).
    # 212,900 and 251,300, 298 and 340 on 2026-12-24: save_spec_flow,
    # remove_spec_flow, save_spec_data and remove_spec_data at
    # config_only, a spec's landscape (the flows between its systems and
    # the data that moves), with link_spec naming the six roles and
    # unlink_spec saying that a system takes its flows and data rows
    # along; about 2,870 bytes (212,807 and 251,212 measured).
    # 213,000 and 251,400 on 2026-12-24: a request names the spec it
    # changes (create_request's spec argument, get_request saying it),
    # update_request's flows and data rows carry their ids, and
    # get_spec_history says the request a change came from; about 140
    # bytes (212,947 and 251,352 measured).
    # 213,600 and 252,000, 300 and 342 on 2026-12-25: delete_spec and
    # delete_request at config_only, what the pages delete and no tool did;
    # about 490 bytes (213,485 and 251,889 measured).
    # 214,150 and 252,800 on 2026-12-26: the correlation header, which ties
    # an integration's backend calls to the request they were made for:
    # update_tenant_recording's correlation_header, a reverse site's
    # send_correlation_id and, at masked, the traffic searches'
    # correlation_id, with their descriptions cut to the minimum; about 570
    # and 800 bytes (214,052 and 252,688 measured).
    # 214,400 and 253,050 on 2026-12-26: plan_request's yeses and
    # change_request_status's without_yes, so a client approves a request
    # whose systems have someone who decides, as the page does; about 240
    # bytes (214,289 and 252,925 measured).
    # masked 253,950 and 343 on 2026-12-26: compare_traffic_with_pipeline,
    # recorded requests of an old system run through a new pipeline and what
    # differs, so the assistant can say whether the pipeline is ready to take
    # over, where it otherwise previewed and read exchanges one by one; about
    # 870 bytes (253,797 measured).
    # 302 and 345 on 2026-12-27: create_pipeline_draft and
    # discard_pipeline_draft, and request and pipeline_itself on the
    # pipeline text and test tools, so what is changed for a request goes in
    # its own draft and not in the pipeline or in people's unsaved edits. About
    # 3,800 and 4,700 bytes (218,412 and 258,864 measured).
    # 306 and 352 on 2026-12-31: the seven migration tools, four of them at
    # config_only (list_, create_, update_ and switch_migration), so the
    # assistant says where a move from another platform stands and does the
    # page's steps, where it had no way to see one. About 2,750 and 4,500
    # bytes (221,319 and 263,480 measured).
    # 313 and 360 on 2026-12-31: the eight simulation tools, for a tenant with
    # the simulator on (the budget is measured with it on since then), so the
    # assistant can say how a run went, where it guessed from recorded traffic.
    # The traffic and Observatory tools say less in return (224,616 and
    # 266,572 measured).
    config_only: %{tools: 224_800, count: 313},
    masked: %{tools: 266_750, count: 360},
    # The compact profile (`Turn.ToolProfile`), at the masked level: 20
    # tools and about 21 KB. A pipeline is read and written as YAML text
    # there; the JSON tools for the same (get, create, update and
    # validate_pipeline) are not offered to the assistant at all
    # (`ToolScope.never_for_assistant/0`).
    # 22 and 23,000 on 2026-11-10: grep_pipelines and
    # find_pipeline_references in the core, which answer what a list and a
    # read of each pipeline did (`docs/PIPELINE_QUERY_RESEARCH.md`).
    # 24,200 on 2026-12-27: the same arguments, on the text tools.
    compact: %{tools: 24_200, count: 22},
    # The core plus the tools of the page's area (`ToolProfile.area/1`).
    # 34,300 on 2026-11-18: the two reverse site upstream arguments above,
    # in the Reverse sites tab's area.
    # 35,700 on 2026-12-27, with the core.
    # 35,900 on 2026-12-31: compare_traffic_with_pipeline says that it runs
    # one pipeline only (35,775 measured).
    compact_page: %{tools: 35_900},
    # It names the small pieces below, so a model reads those and not
    # the whole guide and catalogue. Measured with the user's name "Ada"
    # (`reference_name/0`), as the budget test fills it in: a longer name
    # is the user's, not the prompt's (`system_prompt_for/1`).
    # Raised from 5,300 on 2026-12-24 for the paragraph on specs (what a
    # spec and a scenario are, read them before changing a pipeline, ask
    # rather than guess, never weaken one to pass a test) and the bracket
    # line naming the specs; about 400 bytes (5,702 measured).
    # 5,900 on 2026-12-24: the same paragraph saying what a spec is in
    # the pages' words (what happens today for one thing that flows
    # between systems, topics for the tools' heading) and that the why
    # may be in get_spec_history; about 160 bytes (5,860 measured).
    # 6,200 on 2026-12-27: a request draft and people's unsaved edits told
    # apart; how a request is built rides on its own turns only.
    # 6,300 on 2026-12-31: links to a migration, a request and a spec
    # (6,259 measured).
    system_prompt: 6_300,
    # The same with the tenant's notes at their cap
    # (`Assistant.TenantSettings`, #{2_048} bytes) and the line that
    # introduces them.
    system_prompt_with_notes: 6_300 + 2_100,
    # Raised from 8,800 on 2026-12-27: join_editing_session says that what it
    # joins is no request's draft, and which call is (8,974 measured).
    largest_tool: 9_000,
    # get_pipeline_guide without a topic: the core, which step for which
    # change, and an index. Raised from 14,800 on 2026-11-14 for the
    # anypoint_mq plugin's id in its plugin list (14,808 bytes measured),
    # and from 14,900 on 2026-12-05 when JavaScript, Lua 5.4 and WebAssembly
    # module shipped, three more ids in that list (14,910 bytes measured).
    guide_core: 15_000,
    # Any one topic of it: a section, or a plugin's notes (script's
    # carries the Lua brief).
    guide_topic: 12_500,
    # The recipes topic: the first recipes in full and one index line for
    # each of the rest (`Pipelines.RecipeIndex`), so it keeps its size as
    # recipes are added; a recipe:<slug> topic is any one topic. Raised
    # from 6,000 on 2026-11-08 for the four plugin packages' recipes, one
    # index line each (about 100 bytes a line; 6,017 bytes measured).
    recipes_topic: 6_400,
    # One migration guide (`Assistant.MigrationGuides`, topic
    # migrate:<slug>), shipped, a plugin's or a tenant's, and a tenant's
    # edit of a shipped one: the most bytes of its text. A guide is read
    # whole when the model asks for it, as a guide topic is, so it is
    # held under the topic's 12,500: 10 KB of text leaves 2,260 bytes for
    # the closing line it is served with (about 270) and the JSON escaping
    # of its newlines and quotes, one byte each: the shipped guides escape
    # about one byte in a hundred, so a guide could escape one in six and
    # still fit (`migration_guides_test`). They are 2–4 KB each, so a
    # tenant's own has room for its platform's whole vocabulary.
    migration_guide: 10_240,
    # describe_pipelines with one plugin set. Configuration's is the
    # largest (9.6 KB with its two body index fields).
    plugin_entry: 9_700
  }

  @reference_name "Ada"

  @doc """
  The user's name the `system_prompt` budgets are measured with, which the
  prompt's first line names ("…, working with Ada.").
  """
  @spec reference_name() :: String.t()
  def reference_name, do: @reference_name

  @doc """
  The `system_prompt` budget for a prompt filled in for `user_name`: the
  budget, and the bytes its name has beyond `reference_name/0`, so the
  tenant page's Context view does not flag the shipped prompt for a viewer
  with a long name.
  """
  @spec system_prompt_for(String.t() | nil) :: pos_integer()
  def system_prompt_for(user_name) do
    extra = byte_size(user_name || "") - byte_size(@reference_name)
    @budgets.system_prompt + max(extra, 0)
  end

  @doc "Every budget, by name."
  @spec all() :: map()
  def all, do: @budgets

  @doc "The budget `name`; a level's (`:config_only`, `:masked`) is a map of `tools` and `count`."
  @spec get(atom()) :: pos_integer() | map()
  def get(name), do: Map.fetch!(@budgets, name)
end
