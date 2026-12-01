# frozen_string_literal: true

require_relative "naming"

module Rubot
  module Mcp
    # What an offered name was called before it had to be sanitized.
    #
    # A timeline row is built from a name and its arguments and nothing else —
    # that is the contract Rubot::ToolCaption keeps for every surface — so a
    # tool published as `create.issue` would read as `create_issue`. The
    # definitions are read where the pages are rendered (the main Ractor), so
    # the mapping is kept there, written at the moment the rows are read.
    #
    # It is a display cache, not a second source of truth: nothing decides
    # anything from it, and a name it does not know falls back to the offered
    # name the model was shown. Ractor-local on purpose — a shared constant
    # would be a cross-Ractor write for a caption, and a Ractor that has not
    # read any definitions has nothing to look up anyway.
    module Labels
      KEY = :rubot_mcp_labels

      module_function

      def remember(definitions)
        store = (Ractor.current[KEY] ||= {})
        Array(definitions).each do |definition|
          name = definition.name.to_s
          next if name.empty?

          Array(definition.catalog).each do |tool|
            published = tool["name"].to_s
            next if published.empty?

            store[Naming.offered_name(name, published)] = [ name, published ]
          end
        end
        nil
      end

      # [server, published name], or nil when this Ractor never read a
      # definition that publishes this tool.
      def published(offered)
        store = Ractor.current[KEY]
        return nil unless store.is_a?(Hash)

        store[offered.to_s]
      end

      # The tests build servers one after another in one process; a name from
      # the previous one must not answer for the next.
      def clear
        Ractor.current[KEY] = {}
      end
    end
  end
end
