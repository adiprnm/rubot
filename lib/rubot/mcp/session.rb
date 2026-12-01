# frozen_string_literal: true

module Rubot
  module Mcp
    # The MCP tools one turn is offered, and the connections they run over.
    #
    # A session is built from stored definitions and nothing else: it reads
    # their catalogs, drops an empty or colliding one, and hands back ordinary
    # tools. Building it starts no process — the connection opens the first
    # time one of that server's tools is called, and is kept for the life of
    # the session, because the pipes do not travel between Ractors and a
    # reconnect per call would pay the server's boot every time.
    class Session
      attr_reader :definitions, :tools, :notices

      def initialize(definitions, builtin_names: [], persona: nil, on_catalog: nil)
        @definitions = Array(definitions)
        @notices = []
        @connections = {}
        @locks = {}
        @closed = false
        @mutex = Mutex.new
        @on_catalog = on_catalog
        @tools = build_tools(Array(builtin_names).map(&:to_s), persona)
      end

      # Run one call over its server's connection. A failure — unreachable,
      # a timeout, a dropped connection — becomes error text the model can
      # react to, never an exception that ends the turn, and the connection is
      # dropped so the next call tries a fresh one.
      #
      # One server at a time: the whole call, failure included, runs under that
      # server's lock. A stdio connection is one pipe with one line per
      # response, so a second reader steals whatever line arrives first — the
      # call that lost its frame parses half of someone else's answer, waits
      # for its timeout, or is told its stream was closed by the other thread
      # dropping the connection. Calls to different servers still run in
      # parallel; only the same connection is serialised.
      def call(tool, arguments)
        definition = tool.definition
        with_connection_lock(definition) { run_call(tool, definition, arguments) }
      end


      def close
        # Nothing may be pulled out from under a call: each pipe is closed
        # while holding that server's lock, so a call already running finishes
        # first and comes back with its own answer rather than "stream closed
        # in another thread". The map is emptied and the session marked closed
        # before any wait, so a call arriving now cannot open a new process
        # behind the one being closed.
        pending = @mutex.synchronize do
          @closed = true
          pairs = @connections.map { |name, connection| [ connection, (@locks[name] ||= Mutex.new) ] }
          @connections.clear
          pairs
        end

        pending.each do |connection, lock|
          lock.synchronize do
            connection.close
          rescue StandardError
            nil
          end
        end
      end

      private

      def run_call(tool, definition, arguments)
        connection = connect(definition)
        result = connection.call(tool.published_name, arguments)
        text = result.text.to_s
        return text unless result.error?

        "ERROR: #{definition.name} refused #{tool.published_name}: #{text}"
      rescue Error => e
        drop(definition)
        note(error_notice(definition, e.message))
        "ERROR: #{e.message}"
      rescue StandardError => e
        drop(definition)
        note(error_notice(definition, "#{e.class}: #{e.message}"))
        "ERROR: #{definition.name} failed: #{e.message}"
      end

      # The lock is per server, not per session, so two servers are still
      # called at the same time. Read under @mutex so the map itself is safe;
      # the lock is then held outside it, because a call outlives that read.
      def with_connection_lock(definition)
        lock = @mutex.synchronize { @locks[definition.name] ||= Mutex.new }
        lock.synchronize { yield }
      end

      def build_tools(builtin_names, persona)
        entries = []
        @definitions.each do |definition|
          next unless definition.enabled?
          next unless definition.offered_to?(persona)

          if definition.catalog.empty?
            note(no_catalog_notice(definition))
            next
          end

          definition.catalog.each do |published|
            name = published["name"].to_s
            next if name.empty?

            entries << {
              definition: definition,
              published: name,
              tool: published,
              offered: Naming.offered_name(definition.name, name)
            }
          end
        end

        kept, withheld = Naming.resolve(entries, builtin_names: builtin_names)
        withheld.each do |entry|
          note("#{entry[:server]} tool #{entry[:name]} was withheld: #{entry[:reason]}")
        end

        kept.map do |entry|
          Tool.new(
            session: self,
            definition: entry[:definition],
            published_tool: entry[:tool],
            offered_name: entry[:offered]
          )
        end
      end

      # Open the connection the first time this session needs it, and hand back
      # the one already open afterwards. This is also where a server's catalog
      # is refreshed: what a session was offered came from the row, and the
      # first call is the first chance to learn that the server changed its
      # mind. A refresh that fails is not a failed call — the tools already
      # offered still work.
      def connect(definition)
        @mutex.synchronize do
          # A closed session stays closed: opening here would start a process
          # that nothing is left to shut down.
          raise Error, "#{definition.name}: this session was closed" if @closed

          # Opening a connection is not news: the notice sink is drawn in the
          # error colour, so "connected" read as a failure every turn — and a
          # fresh session per turn said it again. A server that cannot be
          # reached still announces itself through the failure path below.
          @connections[definition.name] ||= begin
            connection = Client.connect(definition)
            refresh_catalog(definition, connection)
            connection
          end
        end
      end

      def refresh_catalog(definition, connection)
        return if @on_catalog.nil?

        catalog = connection.tools
        @on_catalog.call(definition, catalog) unless catalog.nil? || catalog.empty?
      rescue StandardError
        nil
      end

      def drop(definition)
        @mutex.synchronize do
          connection = @connections.delete(definition.name)
          connection&.close
        end
      rescue StandardError
        nil
      end

      def note(text)
        @notices << text unless @notices.include?(text)
      end

      # Two different situations wear the same "no tools" shape, and a reader
      # acts differently on each: never tested means finish the setup, a failed
      # test means go look at the server.
      def no_catalog_notice(definition)
        message = definition.test_message.to_s.strip
        return "#{definition.name} offers no tools: its definition was never tested, so rubot does not know what it publishes" if message.empty?

        "#{definition.name} offers no tools: its last test failed: #{message}"
      end

      def error_notice(definition, message)
        line = "#{definition.name} is not available: #{message}"
        return line unless definition.test_message.to_s.strip.empty?

        line
      end
    end
  end
end
