# frozen_string_literal: true

require_relative "test_helper"
require "rubot"

# Borrowing tools from a remote MCP server over HTTP (ticket 06): the same
# adapter and the same catalog, reached by URL and headers instead of by
# command line.
#
# The server is a fixture that speaks the protocol over HTTP (see
# test/fixtures/mcp/fake_http_server.rb); the SDK is never stubbed.
class TestMcpHttp < Minitest::Test
  FIXTURE = File.expand_path("fixtures/mcp/fake_http_server.rb", __dir__)

  def setup
    @tmpdir = Dir.mktmpdir
    @pids = []
  end

  def teardown
    @pids.each do |pid|
      Process.kill("TERM", pid)
    rescue StandardError
      nil
    end
    @pids.each do |pid|
      Process.wait(pid)
    rescue StandardError
      nil
    end
    FileUtils.remove_entry(@tmpdir) if File.directory?(@tmpdir)
  end

  # The fixture publishes the port it bound to before it serves anything, so a
  # test waits for a file rather than for a socket.
  def start_fixture(env = {})
    port_file = File.join(@tmpdir, "port-#{@pids.length}")
    log = File.join(@tmpdir, "requests-#{@pids.length}.log")
    pid = Process.spawn(
      env.merge("MCP_FIXTURE_PORT_FILE" => port_file, "MCP_FIXTURE_REQUEST_LOG" => log),
      RbConfig.ruby, FIXTURE, out: File::NULL, err: File::NULL
    )
    @pids << pid

    deadline = Time.now + 15
    sleep 0.05 until (File.exist?(port_file) && !File.read(port_file).strip.empty?) || Time.now > deadline
    [ File.read(port_file).to_i, log ]
  end

  def definition(port, headers: {}, **overrides)
    Rubot::Mcp::Definition.new(
      name: "remote", transport: "http", url: "http://127.0.0.1:#{port}/",
      headers: headers, trust: true, timeout: 5, **overrides
    )
  end

  def test_a_remote_server_publishes_and_runs_its_tools
    port, = start_fixture
    client = Rubot::Mcp::Client.connect(definition(port))
    names = client.tools.map { |tool| tool["name"] }
    result = client.call("echo", { "text" => "halo" })
    client.close

    assert_includes names, "echo"
    assert_equal "echo: halo", result.text
    refute result.error?
  end

  # A header written as `$VAR` is read from the environment when the connection
  # opens, so a rotated token reaches rubot without the definition being edited.
  def test_a_header_written_as_a_variable_is_resolved_when_the_connection_opens
    port, log = start_fixture
    ENV["RUBOT_TEST_MCP_TOKEN"] = "token-dari-env"

    client = Rubot::Mcp::Client.connect(
      definition(port, headers: { "Authorization" => "$RUBOT_TEST_MCP_TOKEN" })
    )
    client.tools
    client.close

    seen = File.readlines(log).map { |line| JSON.parse(line) }
    assert_includes seen.map { |entry| entry["authorization"] }, "token-dari-env"
  ensure
    ENV.delete("RUBOT_TEST_MCP_TOKEN")
  end

  def test_a_variable_that_is_not_set_is_a_definition_problem
    port, = start_fixture
    ENV.delete("RUBOT_TEST_MCP_MISSING")

    error = assert_raises(Rubot::Mcp::Error) do
      Rubot::Mcp::Client.connect(
        definition(port, headers: { "Authorization" => "$RUBOT_TEST_MCP_MISSING" })
      )
    end
    assert_includes error.message, "RUBOT_TEST_MCP_MISSING"
  end

  # A server that will not serve a usable protocol version is a definition
  # problem, not a crash on the first call.
  def test_a_server_that_refuses_the_protocol_is_reported_as_a_definition_problem
    port, = start_fixture("MCP_FIXTURE_REFUSE" => "1")

    error = assert_raises(Rubot::Mcp::Error) { Rubot::Mcp::Client.connect(definition(port)) }
    assert_includes error.message, "remote"
  end
end
