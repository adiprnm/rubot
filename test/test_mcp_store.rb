# frozen_string_literal: true

require_relative "test_helper"

# MCP definitions as rows in the sessions database (ticket 03): written, read
# back, updated and deleted through the store, filtered by the row's persona
# list, and handed to a session actor as plain data.
#
# The seams here are the ones a channel uses: the store the pool opens in the
# main Ractor, and the tool list a spawned session answers with. Nothing starts
# a process, because a session offers what was stored rather than what a server
# would say if asked.
class TestMcpStore < Minitest::Test
  FIXTURE = File.expand_path("fixtures/mcp/fake_stdio_server.rb", __dir__)

  CATALOG = [
    {
      "name" => "echo",
      "description" => "say it back",
      "input_schema" => {
        "type" => "object",
        "properties" => { "text" => { "type" => "string" } },
        "required" => [ "text" ]
      }
    },
    {
      "name" => "issue_create",
      "description" => "open an issue",
      "input_schema" => { "type" => "object", "properties" => {}, "required" => [] }
    }
  ].freeze

  def setup
    @dir = Dir.mktmpdir("rubot-mcp-store")
    @sessions = File.join(@dir, "sessions")
    FileUtils.mkdir_p(@sessions)
    # The same file the pool opens: config.yml sits beside it, so
    # Config#sessions_dir resolves to @dir/sessions and the archive to
    # @dir/sessions.db.
    @store = Rubot::Store.new(File.join(@dir, "sessions.db"))
    @spawn_log = File.join(@dir, "spawns.log")
  end

  def teardown
    @store&.close
    FileUtils.remove_entry(@dir) if File.directory?(@dir)
  end

  def definition(**overrides)
    Rubot::Mcp::Definition.new(
      name: "issues",
      command: RbConfig.ruby,
      args: [ FIXTURE ],
      env: { "MCP_FIXTURE_SPAWN_LOG" => @spawn_log },
      trust: true,
      timeout: 5,
      catalog: CATALOG,
      tested_at: "2026-11-30T09:00:00Z",
      **overrides
    )
  end

  # Every field a definition carries has to survive the round trip: the row is
  # the only thing a session reads, so a value the store forgets is a value the
  # server never gets.
  def test_a_definition_round_trips_through_the_store
    saved = definition(personas: %w[writer], trust: true, timeout: 12)
    assert @store.create_mcp_server(saved)

    read = @store.mcp_server("issues")
    refute_nil read
    assert_equal "issues", read.name
    assert_equal "stdio", read.transport
    assert_equal RbConfig.ruby, read.command
    assert_equal [ FIXTURE ], read.args
    assert_equal({ "MCP_FIXTURE_SPAWN_LOG" => @spawn_log }, read.env)
    assert read.trusted?
    assert_equal [ "writer" ], read.personas
    assert read.enabled?
    assert_equal 12, read.timeout
    assert_equal "2026-11-30T09:00:00Z", read.tested_at

    # The catalog round-trips unchanged: what the server published last time is
    # what the next session offers.
    assert_equal CATALOG, read.catalog
  end

  def test_an_update_rewrites_a_definition_in_place
    @store.create_mcp_server(definition)

    changed = definition(
      name: "issues",
      transport: "http",
      url: "http://127.0.0.1:9/mcp",
      headers: { "Authorization" => "Bearer t" },
      command: nil,
      args: [],
      env: {},
      timeout: 3,
      catalog: [ CATALOG.first ],
      tested_at: "2026-11-30T10:00:00Z"
    )
    assert @store.update_mcp_server(changed)

    read = @store.mcp_server("issues")
    assert_equal "http", read.transport
    assert_equal "http://127.0.0.1:9/mcp", read.url
    assert_equal({ "Authorization" => "Bearer t" }, read.headers)
    assert_equal 3, read.timeout
    assert_equal [ CATALOG.first ], read.catalog
    assert_equal 1, @store.mcp_servers.size, "an update must not leave a second row"

    # A name no row holds is a no-op, and the caller can tell.
    refute @store.update_mcp_server(definition(name: "absent"))
  end

  def test_a_definition_can_be_deleted
    @store.create_mcp_server(definition)

    assert @store.delete_mcp_server("issues")
    assert_nil @store.mcp_server("issues")
    assert_empty @store.mcp_servers
    refute @store.delete_mcp_server("issues"), "deleting nothing is not a deletion"
  end

  # The name is the namespace: a second row under it would be a second server
  # claiming the same tools, so the save is refused instead.
  def test_a_second_definition_under_the_same_name_is_refused
    @store.create_mcp_server(definition)

    error = assert_raises(Rubot::Store::McpServers::DuplicateName) do
      @store.create_mcp_server(definition(command: "/bin/false"))
    end
    assert_includes error.message, "issues"

    read = @store.mcp_server("issues")
    assert_equal RbConfig.ruby, read.command, "the refused save must not replace the row"
  end

  # An empty persona list means everywhere, which is what makes the common case
  # need no configuration.
  def test_an_empty_persona_list_is_offered_to_every_persona
    @store.create_mcp_server(definition(personas: []))

    assert_equal [ "issues" ], @store.mcp_servers(persona: "writer").map(&:name)
    assert_equal [ "issues" ], @store.mcp_servers(persona: "customer").map(&:name)
    assert_equal [ "issues" ], @store.mcp_servers.map(&:name)
  end

  def test_a_definition_is_not_offered_to_a_persona_it_does_not_name
    @store.create_mcp_server(definition(personas: %w[writer ops]))
    @store.create_mcp_server(definition(name: "everywhere", personas: []))

    writer = @store.mcp_servers(persona: "writer").map(&:name).sort
    assert_equal %w[everywhere issues], writer

    customer = @store.mcp_servers(persona: "customer").map(&:name)
    assert_equal [ "everywhere" ], customer

    # A store read with no persona is the settings page's view: every row.
    # The filtering that matters to a session happens when its tools are built,
    # where a session with no persona is offered only the install-wide server.
    assert_equal %w[everywhere issues], @store.mcp_servers(persona: nil).map(&:name)

    session = Rubot::Mcp::Session.new(@store.mcp_servers, persona: nil)
    assert_equal %w[mcp__everywhere__echo mcp__everywhere__issue_create],
                 session.tools.map(&:name)
  end

  # A switched-off definition keeps its row — that is the point of switching it
  # off rather than deleting it — and offers nothing to the model.
  def test_a_disabled_definition_offers_nothing
    @store.create_mcp_server(definition(enabled: false))

    session = Rubot::Mcp::Session.new(@store.mcp_servers)
    assert_empty session.tools
    assert_empty session.notices
  end

  # Two situations wear the same "no tools" shape and a reader acts differently
  # on each: never tested means finish the setup.
  def test_a_definition_with_no_catalog_offers_nothing_and_says_it_was_never_tested
    @store.create_mcp_server(definition(catalog: [], tested_at: nil))

    definition = @store.mcp_server("issues")
    refute definition.ever_tested?

    session = Rubot::Mcp::Session.new([ definition ])
    assert_empty session.tools
    notice = session.notices.find { |line| line.include?("never tested") }
    refute_nil notice, "got #{session.notices.inspect}"
    assert_includes notice, "issues"
  end

  # ... and a failed test means go look at the server, which is why the message
  # is kept and repeated rather than flattened into "no tools".
  def test_a_failed_test_is_told_apart_from_a_never_tested_definition
    @store.create_mcp_server(definition(catalog: [], tested_at: nil))
    assert @store.record_mcp_test("issues", status: "failed", message: "command not found: npx",
                                             at: "2026-11-30T11:00:00Z")

    definition = @store.mcp_server("issues")
    assert definition.ever_tested?
    assert_equal "command not found: npx", definition.test_message

    session = Rubot::Mcp::Session.new([ definition ])
    assert_empty session.tools
    notice = session.notices.find { |line| line.include?("failed") }
    refute_nil notice, "got #{session.notices.inspect}"
    assert_includes notice, "command not found: npx"
  end

  # A failed retest must not take away the tools a working connection left
  # behind: those are what a session offers while the server is briefly down.
  def test_a_failed_retest_does_not_wipe_a_working_catalog
    @store.create_mcp_server(definition)
    @store.record_mcp_test("issues", status: "failed", message: "connection refused")

    read = @store.mcp_server("issues")
    assert_equal CATALOG, read.catalog
    assert_equal "connection refused", read.test_message
    refute_empty Rubot::Mcp::Session.new([ read ]).tools
  end

  # The pool reads the rows where the database lives and hands them over as
  # plain data; the session offers the stored catalog without a process.
  def test_a_session_started_after_a_definition_exists_offers_its_tools_without_a_spawn
    @store.create_mcp_server(definition)

    with_pool do |pool|
      handle = pool.for("mcp-offered")
      names = handle.call(:tool_list)

      assert_includes names, "mcp__issues__echo"
      assert_includes names, "mcp__issues__issue_create"
    end

    assert_empty spawns, "offering the catalog must not start the server"
  end

  def test_a_disabled_definition_offers_nothing_to_a_session
    @store.create_mcp_server(definition(enabled: false))

    with_pool do |pool|
      names = pool.for("mcp-disabled").call(:tool_list)
      refute(names.any? { |name| name.start_with?("mcp__") }, "got #{names.inspect}")
    end
  end

  # A row is read when the actor is spawned. A save after that point belongs to
  # the next session: live actors keep the tool list they were built with.
  def test_a_change_saved_after_a_session_started_reaches_only_the_next_session
    @store.create_mcp_server(definition(catalog: [ CATALOG.first ]))

    with_pool do |pool|
      first = pool.for("mcp-live")
      before = first.call(:tool_list)
      assert_includes before, "mcp__issues__echo"
      refute_includes before, "mcp__issues__issue_create"

      @store.update_mcp_server(definition(catalog: CATALOG))

      again = pool.for("mcp-live")
      after = again.call(:tool_list)
      assert_equal before, after, "a live session keeps the tools it was built with"

      next_session = pool.for("mcp-next").call(:tool_list)
      assert_includes next_session, "mcp__issues__echo"
      assert_includes next_session, "mcp__issues__issue_create"
    end
  end

  # No database handle crosses into a session actor: the pool reads in the main
  # Ractor and what the actor is spawned with is a hash per definition. A row
  # or a handle handed to Ractor.new would raise, so the spawn succeeding is
  # part of the proof.
  def test_a_session_actor_is_handed_plain_data_and_no_database_handle
    @store.create_mcp_server(definition)

    with_pool do |pool|
      handed = pool.mcp_definitions_for(nil)

      refute_empty handed
      assert(handed.all? { |entry| entry.is_a?(Hash) }, "got #{handed.map(&:class).inspect}")
      refute(handed.any? { |entry| entry.values.any? { |value| value.is_a?(Rubot::Store) } })
      assert_equal [ "issues" ], handed.map { |entry| entry["name"] }
      assert_equal CATALOG, handed.first["catalog"]

      # Spawning with them is the rest of the proof: a database handle would
      # not cross the boundary at all.
      assert_equal "mcp-plain", pool.for("mcp-plain").call(:session_id)
    end
  end

  private

  def spawns
    File.exist?(@spawn_log) ? File.readlines(@spawn_log).reject(&:empty?) : []
  end

  def with_pool
    pool = Rubot::Actors::SessionPool.new(config: isolated_config(@dir))
    yield pool
  ensure
    pool&.shutdown
  end
end
