# frozen_string_literal: true

require "test_helper"
require "rubot"
require_relative "support/web_channel_support"

module Rubot
  module Web
    # The MCP servers page (ticket 04): what it lists, what saving tests and
    # records, and the one thing it must never show back.
    class TestWebMcpServers < Minitest::Test
      include WebChannelSupport

      FIXTURE = File.expand_path("fixtures/mcp/fake_stdio_server.rb", __dir__)

      def setup
        super
        @channel = channel_with_archive(personas: { "rubot" => { "name" => "Rubot" } }, messages: {})
      end

      def teardown
        super
      end

      def page(query = {})
        res = FakeResponse.new
        @channel.render_mcp_servers(res, FakeRequest.new("/settings/mcp", query: query))
        res.body
      end

      def save(fields)
        res = FakeResponse.new
        @channel.save_mcp_server(res, form_post(fields))
        res
      end

      def store
        Rubot::Archive.current
      end

      def stdio_fields(overrides = {})
        {
          "action" => "save",
          "name" => "fake",
          "transport" => "stdio",
          "command" => RbConfig.ruby,
          "args" => FIXTURE,
          "timeout" => "5",
          "enabled" => "1",
          "trust" => "1"
        }.merge(overrides)
      end

      def test_an_empty_page_says_there_is_no_server_yet
        body = page

        assert_includes body, I18n.t("web.settings.mcp.empty")
        refute_includes body, "fake"
      end

      # Saving a definition that answers stores it, stores the catalog it
      # published, and says the test passed.
      def test_saving_a_working_server_stores_it_and_its_catalog
        save(stdio_fields)

        row = store.mcp_server_row("fake")
        refute_nil row
        assert_equal "ok", row["test_status"]
        refute_empty row["catalog"]

        body = page
        assert_includes body, "fake"
        assert_includes body, I18n.t("web.settings.mcp.ok")
        assert_includes body, I18n.t("web.settings.mcp.tools", count: row["catalog"].length)
      end

      # A definition that cannot answer is kept, and marked untested with the
      # reason (ADR 0021): an ordered setup must not lose the form it just got.
      def test_a_failing_definition_is_stored_and_marked_untested
        save(stdio_fields("command" => "definitely-not-a-command-rubot"))

        row = store.mcp_server_row("fake")
        refute_nil row, "a definition that failed its test must still be stored"
        assert_equal "failed", row["test_status"]
        refute_empty row["test_message"].to_s
        assert_includes page, I18n.t("web.settings.mcp.failed")
      end

      def test_a_second_server_under_the_same_name_is_refused
        save(stdio_fields)
        before = store.mcp_server_row("fake")["command"]

        save(stdio_fields("command" => "/bin/false"))

        assert_equal before, store.mcp_server_row("fake")["command"],
                     "the existing definition must not be overwritten"
      end

      # A token is stored and never rendered back; a field that comes back
      # masked keeps what is stored, so a save does not forget it.
      def test_a_token_is_never_rendered_back_and_survives_a_masked_save
        save(stdio_fields("env" => "API_TOKEN=rahasia-sekali"))

        body = page("edit" => "fake")
        refute_includes body, "rahasia-sekali", "a credential must not come back in the page"
        assert_includes body, Rubot::Web::Routes::McpServers::MASK

        save(stdio_fields("env" => "API_TOKEN=#{Rubot::Web::Routes::McpServers::MASK}",
                          "editing" => "1"))
        assert_equal "rahasia-sekali", store.mcp_server_row("fake")["env"]["API_TOKEN"]
      end

      # The http fields replace the command line: the row stores the url and the
      # headers, and a server that cannot be reached is kept as a failed test
      # rather than rejected.
      def test_an_http_definition_stores_its_url_and_headers
        save("action" => "save", "name" => "remote", "transport" => "http",
             "url" => "http://127.0.0.1:1/", "headers" => "Authorization: Bearer abc",
             "timeout" => "1", "enabled" => "1")

        row = store.mcp_server_row("remote")
        refute_nil row
        assert_equal "http", row["transport"]
        assert_equal "http://127.0.0.1:1/", row["url"]
        assert_equal({ "Authorization" => "Bearer abc" }, row["headers"])
        assert_equal "failed", row["test_status"]
        assert_includes page, I18n.t("web.settings.mcp.failed")
      end

      def test_a_definition_can_be_disabled_and_deleted
        save(stdio_fields)

        save("action" => "toggle", "name" => "fake")
        refute store.mcp_server_row("fake")["enabled"]

        save("action" => "delete", "name" => "fake")
        assert_nil store.mcp_server_row("fake")
      end

      # Two servers whose names sanitize to the same namespace publish the same
      # offered names, so the second one is reported rather than shadowing the
      # first.
      def test_a_colliding_server_is_reported_and_stays_untested
        save(stdio_fields("name" => "a.b"))
        save(stdio_fields("name" => "a b"))

        row = store.mcp_server_row("a b")
        assert_equal "failed", row["test_status"]
        assert_includes row["test_message"].to_s, "a_b"
      end

      # The two transports ask for different things, so only one set is shown at
      # a time (review B3).
      def test_the_form_shows_one_transports_fields_at_a_time
        body = page

        assert_includes body, %(id="mcp-transport")
        assert_includes body, %(data-mcp-transport="stdio")
        assert_includes body, %(data-mcp-transport="http")
        assert_includes body, "group.hidden",
                        "the page must hide the set the chosen transport does not use"
      end

      # --- pasting what another harness already has ----------------------

      # A URL on its own is a server: the name is the host, the transport is
      # http, and the test is the same one a typed form gets.
      def test_a_pasted_url_becomes_a_server_named_after_its_host
        save("action" => "import", "import" => "http://127.0.0.1:1/mcp")

        row = store.mcp_server_row("127.0.0.1")
        refute_nil row
        assert_equal "http", row["transport"]
        assert_equal "http://127.0.0.1:1/mcp", row["url"]
        assert_equal "failed", row["test_status"]
      end

      # The block those clients keep in their config, pasted whole: command,
      # arguments, environment and name all come out of it.
      def test_a_pasted_mcp_servers_block_becomes_a_working_server
        save(
          "action" => "import",
          "import" => JSON.generate(
            "mcpServers" => {
              "fake" => { "command" => RbConfig.ruby, "args" => [ FIXTURE ],
                          "env" => { "MCP_FIXTURE_SPAWN_LOG" => File.join(Dir.tmpdir, "mcp-import.log") } }
            }
          )
        )

        row = store.mcp_server_row("fake")
        refute_nil row
        assert_equal "stdio", row["transport"]
        assert_equal RbConfig.ruby, row["command"]
        assert_equal [ FIXTURE ], row["args"]
        assert_equal "ok", row["test_status"]
        refute_empty row["catalog"]
      end

      # `"command": "npx -y server"` is one string in some configs.
      def test_a_command_written_as_one_string_is_split
        save("action" => "import", "import" => JSON.generate(
          "mcpServers" => { "npm_thing" => { "command" => "/bin/false --flag value" } }
        ))

        row = store.mcp_server_row("npm_thing")
        refute_nil row
        assert_equal "/bin/false", row["command"]
        assert_equal %w[--flag value], row["args"]
      end

      def test_nothing_recognizable_is_reported_and_stores_nothing
        save("action" => "import", "import" => "halo dunia")

        assert_empty store.mcp_server_rows
      end

      # A server with no name typed takes one from its address.
      def test_a_server_without_a_name_takes_the_host_of_its_url
        save("action" => "save", "transport" => "http", "url" => "http://127.0.0.1:1/", "timeout" => "1")

        refute_nil store.mcp_server_row("127.0.0.1")
      end

      # --- testing before saving -----------------------------------------

      # The button answers "is this right?" and nothing else: the same test a
      # save runs, with nothing written and the form returned as typed.
      def test_testing_a_definition_reports_the_answer_and_stores_nothing
        res = save(stdio_fields.merge("test" => "1"))
        body = res.body.to_s

        assert_empty store.mcp_server_rows, "a test must not store anything"
        assert_includes body, I18n.t("web.settings.mcp.test_ok")
        assert_includes body, FIXTURE, "the form must come back with what was typed"
      end

      def test_a_failing_test_says_why_and_stores_nothing
        res = save(stdio_fields.merge("test" => "1",
                                      "command" => "definitely-not-a-command-rubot"))
        body = res.body.to_s

        assert_empty store.mcp_server_rows
        assert_includes body, I18n.t("web.settings.mcp.test_failed")
        assert_includes body, "definitely-not-a-command-rubot"
      end

      # A test that returned a token would undo the one rule the page keeps.
      def test_a_masked_value_comes_back_as_the_mask
        res = save(stdio_fields.merge(
          "test" => "1",
          "env" => "API_TOKEN=#{Rubot::Web::Routes::McpServers::MASK}"
        ))

        assert_includes res.body.to_s, Rubot::Web::Routes::McpServers::MASK
      end
    end
  end
end
