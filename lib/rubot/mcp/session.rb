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
        @mutex = Mutex.new
        @on_catalog = on_catalog
        @tools = build_tools(Array(builtin_names).map(&:to_s), persona)
      end

      # Run one call over its server's connection. A failure — unreachable,
      # a timeout, a dropped connection — becomes error text the model can
      # react to, never an exception that ends the turn, and the connection is
      # dropped so the next call tries a fresh one.
      def call(tool, arguments)
        definition = tool.definition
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

      def close
        @mutex.synchronize do
          @connections.each_value do |connection|
            connection.close
          rescue StandardError
            nil
          end
          @connections.clear
        end
      end

      private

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
          @connections[definition.name] ||= begin
            connection = Client.connect(definition)
            refresh_catalog(definition, connection)
            note("#{definition.name} connected")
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
