# frozen_string_literal: true

module Rubot
  class Agent
    # The MCP tools this turn is offered, and the notices their servers earned.
    #
    # The definitions arrive as plain data from the session actor (the pool
    # reads the rows where the database lives), so nothing here opens a
    # database, and nothing here starts a server: a session built with these
    # definitions only reads their stored catalogs. The connection opens on the
    # first call to one of their tools.
    module McpWiring
      # The lines a reader should see about MCP servers that could not be
      # offered in full — never tested, unreachable, a name collision — plus
      # the state changes that a call discovered.
      def mcp_notices
        @mcp_session ? @mcp_session.notices : []
      end

      def mcp_tools
        @mcp_session ? @mcp_session.tools : []
      end

      # The definitions this agent was built with, unfiltered. A delegated run
      # is handed these rather than the parent's offered set: it answers as its
      # own persona, so its own persona list decides which servers it may use.
      def mcp_definitions
        @mcp_definitions || []
      end

      # Say every notice this session has not reported yet, and remember how
      # far the list was read. A server that could not be offered, a name that
      # was withheld or a call that failed is then visible to the reader rather
      # than only in a log — and said once, because the second saying of the
      # same line reads as a second problem.
      def flush_mcp_notices(callbacks)
        notices = mcp_notices
        reported = @mcp_notices_reported || 0
        pending = notices[reported..] || []
        return if pending.empty?

        @mcp_notices_reported = notices.length
        pending.each { |line| callbacks.notice&.call(line) }
      end

      private

      # Built once with the agent, from the definitions the actor was spawned
      # with. A definition that the persona may not see, or that is switched
      # off, is filtered here and never reaches the registry.
      #
      # A definition arrives as plain data (a hash) because it crossed a Ractor
      # boundary to get here; one built in-process is already a Definition.
      def install_mcp_tools(definitions)
        return if definitions.nil? || definitions.empty?

        @mcp_definitions = Array(definitions).map { |definition| Mcp::Definition.coerce(definition) }
        @mcp_session = Mcp::Session.new(
          @mcp_definitions,
          builtin_names: @tools.names,
          persona: @persona&.slug,
          on_catalog: ->(definition, catalog) { record_mcp_catalog(definition, catalog) }
        )
        @mcp_session.tools.each { |tool| @tools.register(tool) }
      end

      # The catalog a server published on the connection that was just opened,
      # written back where the next session will read it. Nothing here opens a
      # database: the archive is the port this agent already holds, and a
      # caller with none (an in-process agent) simply keeps what the row said.
      def record_mcp_catalog(definition, catalog)
        return unless @archive.respond_to?(:record_mcp_test)

        @archive.record_mcp_test(definition.name, status: "ok", message: nil, catalog: catalog)
      rescue StandardError => e
        warn "[mcp] could not store the catalog of #{definition.name}: #{e.class}: #{e.message}"
      end
    end
  end
end
