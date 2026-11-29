# frozen_string_literal: true

require_relative "test_helper"

# Delegation: one agent hands a self-contained task to another persona. The
# tests here drive Agent#spawn_subagent directly with a fake provider, so no
# network is involved. What matters is the guards, the persona/workspace
# routing, the restricted tool set and the progress events.
class TestDelegate < Minitest::Test
  class AnswerProvider
    attr_reader :name, :prompts

    def initialize(answer = "sub answer")
      @name = "fake"
      @answer = answer
      @prompts = []
    end

    def chat(messages, tools: nil, on_retry: nil)
      @prompts << messages.last&.dig("content").to_s
      { "content" => @answer }
    end

    def chat_stream(messages, tools: nil, on_retry: nil, &_block)
      chat(messages, tools: tools)
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir
    @workspace = File.join(@tmpdir, "workspace")
    FileUtils.mkdir_p(@workspace)
    @config_path = File.join(@tmpdir, "config.yml")
    write_config(delegation: true)
    @config = Rubot::Config.new(@config_path)
    write_personas
  end

  def teardown
    FileUtils.remove_entry(@tmpdir) if File.directory?(@tmpdir)
  end

  def write_config(delegation:, max_per_turn: 4, max_depth: 1)
    File.write(@config_path, {
      "agents" => { "defaults" => { "workspace" => @workspace, "name" => "model-a" } },
      "models" => [
        { "name" => "model-a", "model" => "openai/gpt-4o-mini", "api_key" => "sk-test" },
        { "name" => "model-b", "model" => "openai/gpt-4", "api_key" => "sk-test" }
      ],
      "delegation" => {
        "enabled" => delegation,
        "max_per_turn" => max_per_turn,
        "max_depth" => max_depth
      }
    }.to_yaml)
  end

  def write_personas
    store = Rubot::PersonaStore.new(dir: @tmpdir, legacy_workspace: @workspace)
    store.set("writer", Rubot::Persona.new(
      slug: "writer", name: "Writer", model: "model-b",
      system_prompt: "You are a writer."
    ))
    store.set("researcher", Rubot::Persona.new(
      slug: "researcher", name: "Researcher", system_prompt: "You research."
    ))
  end

  def build_agent(provider: AnswerProvider.new, persona: nil)
    agent = Rubot::Agent.new(config: @config, provider: provider, session_id: "lead", persona: persona)
    agent.subagent_provider = ->(_slug) { AnswerProvider.new }
    agent
  end

  # The agent a delegate call would get for a built-in role, without running it.
  def build_sub(slug)
    agent = build_agent
    persona = Rubot::PersonaStore.new(dir: @tmpdir)[slug]
    agent.send(:build_subagent, persona, slug, "run1", nil)
  end

  # Exactly how SessionActor builds a delegated run in the background: a
  # persona and a `~sub-` session id, with no @subagent flag anywhere.
  def actor_built_agent(slug)
    Rubot::Agent.new(
      config: @config, session_id: "lead~sub-run1",
      persona: Rubot::PersonaStore.new(dir: @tmpdir)[slug]
    )
  end

  def test_delegation_is_off_by_default
    write_config(delegation: false)
    @config = Rubot::Config.new(@config_path)
    agent = build_agent

    result = agent.spawn_subagent(agent_slug: "writer", task: "do it")

    assert_match(/disabled/, result)
  end

  def test_delegates_to_a_persona_and_returns_its_answer
    events = []
    agent = build_agent
    agent.on_subagent = ->(info) { events << info }

    result = agent.spawn_subagent(agent_slug: "writer", task: "write a poem")

    assert_equal "sub answer", result
    phases = events.map { |e| e[:phase] }
    assert_includes phases, :started
    assert_includes phases, :done
    assert(events.all? { |e| e[:agent] == "writer" })
  end

  # A channel that can run the run somewhere else asks for it through
  # `on_delegate`. The turn is answered at once, the run is not started here,
  # and everything the executor needs travels as plain data.
  def test_a_handed_off_delegation_returns_before_anything_runs
    requests = []
    provider = AnswerProvider.new
    events = []
    agent = build_agent(provider: provider)
    agent.on_subagent = ->(info) { events << info }
    agent.on_delegate = ->(request) { requests << request }

    result = agent.spawn_subagent(agent_slug: "writer", task: "write a poem", model: "model-a")

    assert_match(/background/, result)
    assert_equal 1, requests.size
    request = requests.first
    assert_equal "writer", request[:agent]
    assert_equal "write a poem", request[:task]
    assert_equal "model-a", request[:model]
    assert_equal "lead", request[:parent_session]
    refute_empty request[:run_id].to_s
    assert_empty provider.prompts, "nothing may run inside the parent turn"
    assert_equal [ :started ], events.map { |event| event[:phase] }
  end

  # A hand-off that cannot reach the channel — the port is closed because
  # nobody reads the turn any more — has to say so, and has to close the audit
  # row it opened. "Started in the background" would be a promise nothing can
  # keep, and a row left at running is the archive believing in a run that does
  # not exist.
  def test_a_handed_off_delegation_that_cannot_be_delivered_is_reported_as_failed
    archive = FakeArchive.new
    agent = build_agent
    agent.instance_variable_set(:@archive, archive)
    agent.on_delegate = ->(_request) { raise Ractor::ClosedError, "The port was already closed" }

    result = agent.spawn_subagent(agent_slug: "writer", task: "write a poem")

    assert_match(/ERROR/, result)
    refute_match(/started in the background/, result,
                 "nothing is running, so the model must not be told that it is")
    assert_equal 1, archive.started.size
    assert_equal 1, archive.finished.size
    assert_equal "failed", archive.finished.first[:status]
    assert_match(/ClosedError/, archive.finished.first[:error].to_s)
    assert_match(/The port was already closed/, result)
  end

  # And the port is written before the request is: the progress note goes out
  # first, on the same closed port. A rescue placed only around the hand-off
  # would never run, which is how a row stayed at running for good.
  def test_a_progress_note_that_cannot_be_delivered_closes_the_audit_row_too
    archive = FakeArchive.new
    agent = build_agent
    agent.instance_variable_set(:@archive, archive)
    agent.on_subagent = ->(_info) { raise Ractor::ClosedError, "The port was already closed" }
    requests = []
    agent.on_delegate = ->(request) { requests << request }

    result = agent.spawn_subagent(agent_slug: "writer", task: "write a poem")

    assert_match(/ERROR/, result)
    assert_empty requests, "the request never got past the note that precedes it"
    assert_equal 1, archive.started.size
    assert_equal 1, archive.finished.size
    assert_equal "failed", archive.finished.first[:status],
                 "a row opened for a run that never started is closed, not left running"
  end

  # A run that never started gives its slot back. The per-turn limit counts
  # runs the turn started, so a hand-off that failed would otherwise cost the
  # turn a delegation it never got — and the model's next attempt, which may
  # well succeed, would be refused for a limit it did not reach.
  def test_a_failed_hand_off_gives_its_slot_back
    write_config(delegation: true, max_per_turn: 1)
    @config = Rubot::Config.new(@config_path)
    agent = build_agent
    attempts = 0
    agent.on_delegate = lambda do |_request|
      attempts += 1
      raise Ractor::ClosedError, "The port was already closed" if attempts == 1
    end

    first = agent.spawn_subagent(agent_slug: "writer", task: "write a poem")
    second = agent.spawn_subagent(agent_slug: "writer", task: "write another")

    assert_match(/ERROR/, first)
    assert_match(/started in the background/, second,
                 "the slot the failed hand-off spent is not the turn's to lose")
    assert_equal 2, attempts
  end

  # The note that closes the run for the footer travels too, so a channel that
  # is still reading is told the run failed rather than left with a row that
  # spins forever.
  def test_a_failed_start_notes_the_failure_to_a_channel_that_is_still_reading
    archive = FakeArchive.new
    events = []
    agent = build_agent
    agent.instance_variable_set(:@archive, archive)
    agent.on_subagent = ->(info) { events << info }
    agent.on_delegate = ->(_request) { raise Ractor::ClosedError, "The port was already closed" }

    agent.spawn_subagent(agent_slug: "writer", task: "write a poem")

    assert_equal [ :started, :failed ], events.map { |event| event[:phase] },
                 "the run was opened for the footer, so it is closed for the footer"
    assert_equal "failed", archive.finished.first[:status]
  end

  # A background turn has nobody reading it, so the channels' hand-off does not
  # belong to it: the callback still points at the event port of the turn the
  # reader last had open, and writing to a closed port raises from the first
  # progress note. That is how a delegation asked for by a report turn died
  # before it reached the channel.
  def test_a_background_turn_clears_the_hand_off_a_reader_turn_installed
    agent = build_agent
    agent.on_delegate = ->(_request) { raise Ractor::ClosedError, "The port was already closed" }
    agent.on_loop = ->(_request) { nil }
    agent.on_subagent = ->(_info) { nil }

    agent.process_background("laporkan hasilnya")

    assert_nil agent.on_delegate, "the hand-off belongs to the turn it was installed for"
    assert_nil agent.on_loop
    assert_nil agent.on_subagent
  end

  # And with no hand-off left, a job that delegates runs the run itself — the
  # path a channel without one already takes, instead of a promise nothing can
  # keep.
  def test_a_delegation_asked_from_a_background_turn_runs_in_place
    agent = build_agent
    agent.on_delegate = ->(_request) { raise Ractor::ClosedError, "The port was already closed" }
    archive = FakeArchive.new
    agent.instance_variable_set(:@archive, archive)

    agent.process_background("laporkan hasilnya")
    answer = agent.spawn_subagent(agent_slug: "writer", task: "write a poem")

    refute_match(/ERROR/, answer)
    assert_match(/sub answer/, answer)
    assert_equal 1, archive.finished.size
    assert_equal "done", archive.finished.first[:status]
  end

  # The turn is what installs the callback: the channel passes it in, the agent
  # keeps it for the length of the turn, and the delegate tool finds it there.
  def test_process_installs_the_delegate_callback_for_the_turn
    agent = build_agent
    seen = ->(_request) { }

    agent.process("halo", on_delegate: seen)

    assert_same seen, agent.on_delegate
  end

  def test_a_background_answer_is_read_once_and_marked_as_read
    archive = FakeResultsArchive.new([
      { run_id: "r1", agent_slug: "writer", result: "a short poem" },
      { run_id: "r2", agent_slug: "researcher", result: "two sources" }
    ])
    agent = Rubot::Agent.new(config: @config, provider: AnswerProvider.new,
                             session_id: "lead", archive: archive)

    answer = agent.subagent_results

    assert_includes answer, "a short poem"
    assert_includes answer, "two sources"
    assert_equal %w[r1 r2], archive.reported
  end

  def test_reading_one_run_by_id_reports_only_that_run
    archive = FakeResultsArchive.new([
      { run_id: "r1", agent_slug: "writer", result: "a short poem" },
      { run_id: "r2", agent_slug: "researcher", result: "two sources" }
    ])
    agent = Rubot::Agent.new(config: @config, provider: AnswerProvider.new,
                             session_id: "lead", archive: archive)

    answer = agent.subagent_results(run_id: "r2")

    assert_includes answer, "two sources"
    refute_includes answer, "a short poem"
    assert_equal %w[r2], archive.reported
  end

  def test_reading_results_with_nothing_pending_says_so
    agent = Rubot::Agent.new(config: @config, provider: AnswerProvider.new,
                             session_id: "lead", archive: FakeResultsArchive.new([]))

    assert_match(/No delegated run/, agent.subagent_results)
  end

  class FakeResultsArchive
    attr_reader :reported

    def initialize(rows)
      @rows = rows
      @reported = []
    end

    def pending_subagent_results(_session, limit: 20)
      @rows
    end

    def mark_subagent_results_reported(ids)
      @reported = ids
      ids.size
    end

    # Session#load asks the archive first; nil falls back to the JSON file.
    def load(_id, all: false)
      nil
    end
  end

  def test_unknown_agent_is_refused
    agent = build_agent
    result = agent.spawn_subagent(agent_slug: "nobody", task: "do it")
    assert_match(/unknown agent/, result)
  end

  def test_cannot_delegate_to_self
    agent = build_agent(persona: { "slug" => "writer", "name" => "Writer" })
    result = agent.spawn_subagent(agent_slug: "writer", task: "do it")
    assert_match(/current agent/, result)
  end

  def test_sub_agent_uses_the_target_personas_model
    agent = build_agent
    agent.spawn_subagent(agent_slug: "writer", task: "write")

    # The lead's provider is the fake; the sub agent built its own provider
    # from the config, so we check the persona/model resolution instead.
    store = Rubot::PersonaStore.new(dir: @tmpdir, legacy_workspace: @workspace)
    assert_equal "model-b", store["writer"].model
  end

  def test_configured_subagent_model_overrides_the_persona_preset
    @config.apply_settings({ "subagent_model" => "model-a" })
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", nil)

    assert_equal "model-a", sub.instance_variable_get(:@persona).model
    assert_nil sub.instance_variable_get(:@persona).preset
  end

  def test_per_subagent_model_and_thinking_override_the_definition
    @config.set_subagent_settings("writer", "model" => "model-c", "thinking" => "high")
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", nil)

    persona = sub.instance_variable_get(:@persona)
    assert_equal "model-c", persona.model
    assert_nil persona.preset
    assert_equal "high", persona.thinking
  end

  def test_per_subagent_settings_beat_the_global_subagent_model
    @config.apply_settings({ "subagent_model" => "model-a" })
    @config.set_subagent_settings("writer", "model" => "model-c")
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", nil)

    assert_equal "model-c", sub.instance_variable_get(:@persona).model
  end

  def test_explicit_model_override_beats_the_configured_subagent_model
    @config.apply_settings({ "subagent_model" => "model-a" })
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", "model-b")

    assert_equal "model-b", sub.instance_variable_get(:@persona).model
  end

  def test_without_a_configured_subagent_model_the_persona_is_untouched
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", nil)

    assert_equal "model-b", sub.instance_variable_get(:@persona).model
  end

  def test_sub_agent_cannot_delegate_again
    write_config(delegation: true, max_depth: 1)
    @config = Rubot::Config.new(@config_path)
    agent = build_agent

    # Simulate being a sub agent at the depth limit.
    agent.instance_variable_set(:@subagent, true)
    agent.instance_variable_set(:@subagent_depth, 1)

    result = agent.spawn_subagent(agent_slug: "writer", task: "do it")
    assert_match(/cannot delegate further/, result)
  end

  def test_per_turn_limit_is_enforced
    write_config(delegation: true, max_per_turn: 1)
    @config = Rubot::Config.new(@config_path)
    agent = build_agent

    first = agent.spawn_subagent(agent_slug: "writer", task: "one")
    second = agent.spawn_subagent(agent_slug: "researcher", task: "two")

    assert_equal "sub answer", first
    assert_match(/limit reached/, second)
  end

  def test_sub_agent_tool_set_excludes_delegation_and_notifications
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", nil)
    names = sub.tool_definitions.map(&:name)

    refute_includes names, "delegate"
    refute_includes names, "subagent_results"
    refute_includes names, "notify"
    refute_includes names, "cron"
    refute_includes names, "instagram"
  end

  # A config that lists its tools by hand and enables `delegate` has to get the
  # tool that reads the answers too, or background runs hand over results
  # nobody can collect.
  def test_enabling_delegate_also_enables_reading_its_results
    File.write(@config_path, {
      "agents" => { "defaults" => { "workspace" => @workspace, "name" => "model-a" } },
      "models" => [ { "name" => "model-a", "model" => "openai/gpt-4o-mini", "api_key" => "sk-test" } ],
      "tools" => { "shell_exec" => { "enabled" => true }, "delegate" => { "enabled" => true } },
      "delegation" => { "enabled" => true }
    }.to_yaml)
    agent = Rubot::Agent.new(config: Rubot::Config.new(@config_path),
                             provider: AnswerProvider.new, session_id: "lead")
    names = agent.tool_definitions.map(&:name)

    assert_includes names, "delegate"
    assert_includes names, "subagent_results"
    refute_includes names, "notify"
  end

  def test_a_config_without_delegation_gets_no_results_tool
    File.write(@config_path, {
      "agents" => { "defaults" => { "workspace" => @workspace, "name" => "model-a" } },
      "models" => [ { "name" => "model-a", "model" => "openai/gpt-4o-mini", "api_key" => "sk-test" } ],
      "tools" => { "shell_exec" => { "enabled" => true } }
    }.to_yaml)
    agent = Rubot::Agent.new(config: Rubot::Config.new(@config_path),
                             provider: AnswerProvider.new, session_id: "lead")
    names = agent.tool_definitions.map(&:name)

    refute_includes names, "subagent_results"
  end

  def test_sub_agent_session_id_carries_the_sub_marker
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["writer"],
                     "writer", "abc123", nil)

    assert_match(/~sub-abc123\z/, sub.session.id)
  end

  # A fake archive standing in for StoreClient: the agent only needs the three
  # audit methods, and the test checks they are called with the right data.
  class FakeArchive
    attr_reader :started, :finished

    def initialize
      @started = []
      @finished = []
    end

    def start_subagent_run(**args)
      @started << args
    end

    def finish_subagent_run(**args)
      @finished << args
    end

    # Session#load calls this when an archive is present. Returning nil makes
    # it fall back to the JSON file, which is what we want in this test.
    def load(_id, all: false)
      nil
    end

    def append(*); 0; end
    def save_meta(*); true; end
    def message_count(*); 0; end
  end

  def test_delegation_writes_an_audit_trail
    archive = FakeArchive.new
    agent = build_agent
    agent.instance_variable_set(:@archive, archive)

    agent.spawn_subagent(agent_slug: "writer", task: "write a poem")

    assert_equal 1, archive.started.size
    assert_equal "lead", archive.started.first[:parent_session]
    assert_equal "writer", archive.started.first[:agent_slug]
    assert_equal 1, archive.finished.size, archive.finished.inspect
    assert_equal "done", archive.finished.first[:status], archive.finished.first[:error].to_s
    assert_match(/~sub-/, archive.finished.first[:sub_session])
  end

  def test_builtin_subagents_are_available_but_not_user_personas
    store = Rubot::PersonaStore.new(dir: @tmpdir)

    assert_equal 7, store.subagents.size
    assert_equal "Debugger", store["debugger"].name
    refute store.all.key?("debugger")
    refute store.specialists.map(&:first).include?("debugger")
  end

  def test_implementer_subagent_can_write_code
    store = Rubot::PersonaStore.new(dir: @tmpdir)
    persona = store["implementer"]

    assert_equal "Implementer", persona.name
    assert persona.internal
    assert_equal Rubot::SubagentRegistry.allowed_tools("implementer"),
                 %w[file_read file_write search shell_exec]
    refute store.all.key?("implementer")
  end

  def test_delegates_to_a_builtin_subagent
    agent = build_agent

    result = agent.spawn_subagent(agent_slug: "planner", task: "plan a small task")

    assert_equal "sub answer", result
  end

  def test_builtin_subagent_tool_set_is_narrowed_by_allowed_tools
    agent = build_agent
    sub = agent.send(:build_subagent,
                     Rubot::PersonaStore.new(dir: @tmpdir)["researcher"],
                     "researcher", "abc123", nil)
    names = sub.tool_definitions.map(&:name)

    assert_equal [ "web_fetch" ], names
  end

  def test_internal_persona_in_file_is_hidden_from_user_lists
    store = Rubot::PersonaStore.new(dir: @tmpdir)
    store.set("hidden", Rubot::Persona.new(
      slug: "hidden", name: "Hidden", internal: true,
      system_prompt: "You are hidden."
    ))

    refute store.all.key?("hidden")
    refute store.specialists.map(&:first).include?("hidden")
  end

  def test_internal_flag_round_trips_through_persona_hash
    persona = Rubot::Persona.from(Rubot::SubagentRegistry["planner"])

    assert persona.internal
    assert persona.to_h["internal"]
  end

  # Every role names its tools. The list is the whole declaration of what the
  # role may do, so a definition that forgot it fails instead of meaning "all".
  def test_every_role_names_the_tools_it_may_call
    Rubot::SubagentRegistry::DEFINITIONS.each do |definition|
      allowed = definition["allowed_tools"]

      refute_nil allowed, "#{definition["slug"]} must name its tools"
      refute_empty allowed, "#{definition["slug"]} must name at least one tool"
    end
  end

  def test_a_role_that_names_no_tools_is_an_error
    ghost = Rubot::Persona.new(slug: "ghost", name: "Ghost", internal: true)
    agent = Rubot::Agent.new(config: @config, session_id: "lead~sub-ghost", persona: ghost)

    error = assert_raises(ArgumentError) { agent.tool_definitions }

    assert_match(/ghost/, error.message)
  end

  # A list with no writing tool is the definition of read-only, and such a list
  # never carries a shell: a shell can write any file the list was trying to
  # exclude.
  def test_a_role_without_the_write_tool_has_no_shell
    Rubot::SubagentRegistry::DEFINITIONS.each do |definition|
      next if definition["allowed_tools"].include?("file_write")

      refute_includes definition["allowed_tools"], "shell_exec",
                      "#{definition["slug"]}: a shell can write any file the list leaves out"
    end
  end

  def test_reviewer_is_offered_the_reading_tools_only
    tools = build_sub("code_reviewer").tool_definitions

    assert_equal %w[file_read search], tools.map(&:name)
    assert(tools.none?(&:writes?), "every tool a reviewer is offered must be a reading tool")
  end

  def test_reviewer_is_offered_no_write_operation
    tool = build_sub("code_reviewer").tool_definitions.find { |t| t.name == "file_read" }

    assert_equal %w[read list info], tool.parameters["properties"]["operation"]["enum"]
    refute_match(/^- (edit|write|append|delete):/, tool.description)
    refute_match(/\bwrite\b/, tool.description)
  end

  def test_reviewer_cannot_write_through_the_write_tool
    sub = build_sub("code_reviewer")
    path = File.join(@workspace, "target.txt")
    File.write(path, "keep me\n")

    result = sub.execute_tool("file_write", { "operation" => "write", "path" => path, "content" => "gone" })

    assert_match(/Refused/, result)
    assert_match(/file_write/, result)
    assert_equal "keep me\n", File.read(path)
  end

  def test_a_hallucinated_tool_name_is_refused
    sub = build_sub("code_reviewer")

    assert_match(/Refused/, sub.execute_tool("make_it_up", { "path" => @workspace }))
    assert_match(/Refused/, sub.execute_tool("shell_exec", { "command" => "true" }))
  end

  # A read-only role is refused every tool it was not offered, not only the
  # file ones: a registered tool is still out of reach when the list leaves it
  # out.
  def test_every_tool_outside_the_offered_set_is_refused
    sub = build_sub("code_reviewer")
    refused = %w[shell_exec cron loop memory notify send_files instagram delegate file_write]
    registered = refused.select { |name| sub.tools.get(name) }

    refute_empty registered, "the registry should have tools outside a reviewer's list"
    registered.each do |name|
      result = sub.execute_tool(name, { "operation" => "list" })

      assert_match(/Refused/, result, "#{name} must not reach a read-only role")
      assert_match(/#{name}/, result)
    end
  end

  def test_read_only_agent_has_no_shell_to_run
    sub = build_sub("code_reviewer")
    marker = File.join(@workspace, "touched")

    result = sub.execute_tool("shell_exec", { "command" => "touch #{marker}" })

    assert_match(/Refused/, result)
    refute File.exist?(marker)
  end

  def test_write_roles_still_get_their_write_tools
    tools = build_sub("implementer").tool_definitions
    names = tools.map(&:name)

    assert_includes names, "shell_exec"
    assert_includes names, "file_read"
    assert_includes names, "file_write"
    assert(tools.any?(&:writes?))
  end

  # The spawn path does not decide the capability: the tools the role is offered
  # do. A background run is built by SessionActor from a persona alone, which is
  # what this test reproduces.
  def test_read_only_is_derived_from_the_tool_list_on_every_spawn_path
    agent = actor_built_agent("code_reviewer")
    definitions = agent.tool_definitions

    refute definitions.any?(&:writes?), "a role offered no writing tool cannot write"
    assert_equal %w[file_read search], definitions.map(&:name)
  end

  def test_actor_built_reviewer_cannot_write_a_file
    agent = actor_built_agent("code_reviewer")
    path = File.join(@workspace, "taboo.txt")
    File.write(path, "keep\n")

    result = agent.execute_tool("file_write",
                                { "operation" => "write", "path" => path, "content" => "gone" })

    assert_match(/Refused/, result)
    assert_equal "keep\n", File.read(path)
  end

  # The web channel's background path builds a sub agent from a user persona.
  # The lead-only tools have to come off there too, not only on the sync path.
  def test_background_delegate_loses_the_lead_only_tools
    agent = Rubot::Agent.new(
      config: @config, session_id: "lead~sub-run1",
      persona: { "slug" => "writer", "name" => "Writer", "system_prompt" => "You write." }
    )
    names = agent.tool_definitions.map(&:name)

    refute_includes names, "delegate"
    refute_includes names, "cron"
    refute_includes names, "instagram"
  end

  def test_the_role_definition_carries_no_capability_flag
    refute Rubot::SubagentRegistry["code_reviewer"].key?("read_only")
    refute Rubot::SubagentRegistry["code_reviewer"].key?("allowed_tools")
  end
end
