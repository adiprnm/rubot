# frozen_string_literal: true

require_relative "actors/session_actor"

module Rubot
  module Actors
    # Main-Ractor-side proxy for a SessionActor.
    #
    # It mirrors the subset of the Agent API used by channels and the REPL,
    # so command handlers can be written once for both legacy (in-process
    # Agent) and actor modes.
    class SessionHandle
      # Errors the actor reports by name keep their class on this side of the
      # Ractor boundary, so callers can tell "the provider throttled us" from
      # an unexpected failure instead of matching on a message string.
      PASSTHROUGH_ERRORS = {
        "Rubot::RateLimitError" => Rubot::RateLimitError,
        "Rubot::Cancelled" => Rubot::Cancelled,
        "Rubot::QuotaExhaustedError" => Rubot::QuotaExhaustedError,
        "Rubot::QuotaError" => Rubot::QuotaExhaustedError,
        "Rubot::UsageQuotaError" => Rubot::QuotaExhaustedError,
        "Rubot::InsufficientQuotaError" => Rubot::QuotaExhaustedError,
        "Rubot::QuotaExceededError" => Rubot::QuotaExhaustedError,
        "Rubot::UsageQuotaExhaustedError" => Rubot::QuotaExhaustedError,
        "Rubot::UsageLimitError" => Rubot::QuotaExhaustedError
      }.freeze

      attr_reader :session_id
      # What the last turn's round cap was, when it reached one (see
      # Agent#last_round_cap). A loop's runner reads it after the turn to write
      # the fact into the iteration's log entry; an ordinary turn leaves it nil.
      attr_reader :last_round_cap
      # The context ceiling the last turn reached, when it reached one (see
      # Agent#last_context_ceiling): the other thing an iteration can stop at,
      # carried the same way and for the same reason.
      attr_reader :last_context_ceiling

      def initialize(ractor, session_id, stop_port = nil)
        @ractor = ractor
        @session_id = session_id.to_s
        @stop_port = stop_port
        @views = {}
      end

      # Stop the turn running in this session. This must not be a normal
      # request: the actor is busy running the turn, so the request would only
      # be read after it finished. The signal goes straight to the watcher
      # thread that lives inside the session Ractor.
      #
      # `id` names the background turn the stop is meant for (see
      # #process_background). A caller that started a turn which nobody typed —
      # a report on its deadline — has to name it: the message can be waiting in
      # the queue behind a turn of the reader's, and a stop without an identity
      # ends whichever turn is running, which is the reader's. Naming it also
      # withdraws the turn if it never started. Without an id the stop is the
      # reader's and reaches whatever is running, as it always did.
      def cancel!(id = nil)
        return false unless @stop_port

        @stop_port << (id ? [ :stop, id ] : :stop)
        true
      rescue Ractor::ClosedError
        false
      end

      # Queue a message for the turn already running in the session actor,
      # without blocking. Like #cancel!, this bypasses the request queue:
      # the actor only reads requests once the turn has finished. The message
      # is delivered between rounds by the agent itself.
      def steer(text)
        return false unless @stop_port
        return false if text.to_s.strip.empty?

        @stop_port << [ :steer, text.to_s ]
        true
      rescue Ractor::ClosedError
        false
      end

      # Synchronous request/reply to the session Ractor.
      def call(op, **payload)
        port = Ractor::Port.new
        @ractor.send({ type: :request, op: op, port: port }.merge(payload))
        status, value = port.receive
        raise ActorError, value.to_s if status == :error
        value
      ensure
        port&.close
      end

      def process(message, on_tool_call: nil, on_tool_result: nil, on_progress: nil, on_confirm: nil,
                  on_ask: nil,
                  on_assistant_text: nil, on_reasoning: nil, on_steer: nil, on_stopped: nil, on_usage: nil,
                  on_subagent: nil, on_compaction: nil, on_compaction_start: nil, on_compaction_failed: nil,
                  on_notice: nil,
                  on_delegate: nil, on_loop: nil, stream: true, &on_chunk)
        events = Ractor::Port.new
        control = nil
        @last_round_cap = nil
        @last_context_ceiling = nil

        @ractor.send({ type: :message, text: message, events: events, stream: stream })

        response = +""
        loop do
          event = events.receive
          case event[0]
          when :control
            # Port created by the session Ractor; we may only send on it.
            control = event[1]
          when :chunk
            on_chunk&.call(event[1])
          when :assistant_text
            on_assistant_text&.call(event[1])
          when :thinking
            on_reasoning&.call(event[1])
          when :tool_started
            on_tool_call&.call(event[1], event[2], event[3])
          when :tool_finished
            on_tool_result&.call(event[1], event[2], event[3])
          when :progress
            on_progress&.call(event[1], event[2])
          when :usage
            on_usage&.call(event[1])
          when :subagent
            on_subagent&.call(event[1])
          when :delegate
            # The channel runs this one somewhere else; the actor has already
            # moved on with the rest of the turn.
            on_delegate&.call(event[1])
          when :loop
            # Same shape, same reason: a runner is a thread, a pool and a
            # lambda, and none of those can be handed to a tool inside a Ractor.
            on_loop&.call(event[1])
          when :compaction
            on_compaction&.call(event[1])
          when :compaction_start
            on_compaction_start&.call
          when :compaction_failed
            on_compaction_failed&.call
          when :notice
            on_notice&.call(event[1])
          when :steered
            on_steer&.call(event[1])
          when :stopped
            on_stopped&.call
          when :confirm
            answered = begin
              on_confirm ? on_confirm.call(event[2], event[3], event[4]) : false
            rescue StandardError
              false # fail closed; never leave the actor blocked on a reply
            end
            raise ActorError, "confirmation channel not established" unless control

            control << [ :confirm_result, event[1], answered ]
          when :ask
            # The question itself travels out; the reader's answer travels back.
            # A channel that has no way to ask answers with an expiry, which is
            # the honest thing: the model then decides on its own.
            answer = begin
              on_ask ? on_ask.call(event[2]) : { outcome: :expired }
            rescue StandardError
              { outcome: :expired } # never leave the actor blocked on a reply
            end
            raise ActorError, "question channel not established" unless control

            control << [ :ask_result, event[1], answer ]
          when :done
            @last_round_cap = event[2].is_a?(Hash) ? event[2][:round_cap] : nil
            @last_context_ceiling = event[2].is_a?(Hash) ? event[2][:context_ceiling] : nil
            response = event[1].to_s
            break
          when :error
            raise translate_error(event[1], event[2], event[3])
          end
        end

        response
      ensure
        events&.close
      end

      # Rebuild the error the session actor caught. The actor can only send
      # strings, so known classes are mapped back explicitly; everything else
      # becomes an ActorError. Backtraces from inside the Ractor are kept for
      # RUBOT_DEBUG=1 only: a rate limit is not a bug, and a stack trace in
      # the chat is noise.
      def translate_error(name, message, trace)
        klass = PASSTHROUGH_ERRORS[name.to_s]
        text = message.to_s
        if klass == Rubot::RateLimitError
          return Rubot::RateLimitError.new(nil, message: text)
        end
        if klass == Rubot::QuotaExhaustedError
          return Rubot::QuotaExhaustedError.new(nil, message: text)
        end
        return klass.new(text) if klass

        frames = Array(trace)
        text = "#{name}: #{text}" unless name.to_s.empty?
        text = "#{text}\n#{frames.join("\n")}" if Rubot.debug? && !frames.empty?
        ActorError.new(text)
      end

      def process_cron(text, fresh: false)
        call(:process_cron, text: text, fresh: fresh)
      end

      # A turn the reader did not speak: the text is context, the answer is what
      # lands in the transcript. A block is handed the answer as it is written,
      # so the channel can show it arriving.
      # `id` names this turn for anyone who may want to stop it later without
      # stopping the reader's own turn: a report's deadline is exactly that case
      # (see Web::Reports#deliver_report), and the actor uses it to withdraw the
      # message if it is still waiting in the queue when the stop arrives.
      def process_background(text, label: "", fresh: false, tools: true, max_rounds: nil, id: nil,
                             &on_chunk)
        events = Ractor::Port.new
        # A background turn waits on a port that only the actor can write to, so
        # when it never answers there is nothing in this Ractor that can say
        # where it went: the id here is what a log line on the other side has to
        # be matched against.
        warn "[actor] background -> #{@session_id} via #{@ractor.object_id}" if Rubot.debug?
        @ractor.send({ type: :background, id: id, text: text, label: label, fresh: fresh,
                       tools: tools, max_rounds: max_rounds, events: events })

        loop do
          event = events.receive
          case event[0]
          when :chunk
            on_chunk&.call(event[1])
          when :done
            return event[1]
          when :error
            raise ActorError, "#{event[1]}: #{event[2]}"
          end
        end
      ensure
        events&.close
      end

      # Name a conversation opened by a job, which has no user message of its
      # own to take a name from.
      def set_session_title(title)
        call(:set_session_title, title: title)
      end

      # Run post-answer learning (memory extraction, feedback) in the actor
      # that owns the session.
      def flush_learning
        call(:flush_learning)
      end

      def startup_info
        call(:info)
      end

      def usage_report
        call(:usage_report)
      end

      def opencode_usage
        call(:opencode_usage)
      end

      def active_model_name
        call(:active_model_name)
      end

      def active_model_preset
        call(:active_model_preset)
      end

      def model_presets
        call(:model_presets)
      end

      # The models the provider supports, from its /models catalog.
      def provider_models
        call(:provider_models)
      end

      def use_model(name)
        call(:use_model, name: name)
      end

      def use_model_preset(name, preset: nil)
        call(:use_model_preset, name: name, preset: preset)
      end

      # Switch the session's reasoning effort ("thinking level"). nil or ""
      # means "follow the config default" again.
      def use_thinking(level)
        call(:use_thinking, level: level)
      end

      # The effort this session actually runs on: its own choice, the persona
      # default, or the effort its preset carries.
      def thinking_level
        call(:thinking_level)
      end

      def persona
        call(:persona)
      end

      # Auto mode: the flag lives in the session Ractor (the agent that acts on
      # it) and is persisted to config.yml by the agent itself.
      def auto_approve?
        call(:auto_approve)
      end

      def set_auto_approve(value)
        call(:set_auto_approve, value: value)
      end

      # The session handle exposes plain data, matching Agent#persona_info.
      def persona_info
        persona
      end

      def set_persona(persona)
        call(:set_persona, persona: persona)
      end

      def clear_session
        call(:clear_session)
      end

      def compact_session
        call(:compact_session)
      end

      # Rebuild the system prompt on the next request (see
      # Agent#repin_system_prompt). The actor answers this like any other
      # request, so a caller must not send it while a turn is running.
      def repin_system_prompt
        call(:repin_prompt)
      end

      def context_window_tokens
        call(:context_window)
      end

      def estimated_context_tokens
        call(:estimated_context)
      end

      def config
        @views[:config] ||= ConfigView.new(self)
      end

      def provider
        @views[:provider] ||= ProviderView.new(self)
      end

      def session
        @views[:session] ||= SessionView.new(self)
      end

      def tools
        @views[:tools] ||= ToolsView.new(self)
      end

      def soul
        @views[:soul] ||= ContentView.new(self, :soul)
      end

      def memory
        @views[:memory] ||= ContentView.new(self, :memory)
      end

      def agents_file
        @views[:agents] ||= ContentView.new(self, :agents)
      end

      def skill_registry
        @views[:skills] ||= SkillRegistryView.new(self)
      end

      class ConfigView
        def initialize(handle)
          @handle = handle
        end

        def models
          @handle.call(:models)
        end

        def model_entry_by_name(name)
          @handle.call(:model_entry, name: name)
        end

        def active_model_entry
          @handle.call(:active_model_entry)
        end

        def workspace
          @handle.call(:workspace)
        end

        def external_editor
          @handle.call(:external_editor)
        end

        def name
          @handle.call(:active_model_name)
        end
      end

      class ProviderView
        def initialize(handle)
          @handle = handle
        end

        def name
          @handle.call(:provider_name)
        end
      end

      class SessionView
        def initialize(handle)
          @handle = handle
        end

        def id
          @handle.session_id
        end

        def message_count
          @handle.call(:message_count)
        end

        def model_override
          @handle.call(:session_model_override)
        end

        def forced_skill
          @handle.call(:forced_skill)
        end

        def model_preset
          @handle.call(:model_preset)
        end

        def thinking_level
          @handle.call(:thinking_level)
        end

        def forced_skill=(name)
          if name.nil? || name.to_s.empty?
            @handle.call(:clear_forced_skill)
          else
            @handle.call(:set_forced_skill, name: name)
          end
        end

        def save!
          nil
        end
      end

      class ContentView
        OPS = {
          soul:   { enabled: :soul_enabled,   content: :soul_content },
          memory: { enabled: :memory_enabled, content: :memory_read },
          agents: { enabled: :agents_enabled, content: :agents_raw }
        }.freeze

        def initialize(handle, kind)
          @handle = handle
          @ops = OPS.fetch(kind)
        end

        def enabled?
          @handle.call(@ops[:enabled])
        end

        def to_s
          @handle.call(@ops[:content]).to_s
        end

        def read
          to_s
        end

        def raw
          to_s
        end
      end

      class ToolView
        attr_reader :name

        def initialize(handle, name)
          @handle = handle
          @name = name
        end

        def description
          @handle.call(:tool_description, name: @name).to_s
        end
      end

      class ToolsView
        def initialize(handle)
          @handle = handle
          @proxies = {}
        end

        def get(name)
          @proxies[name] ||= ToolProxy.new(@handle, name)
        end

        def all
          @handle.call(:tool_list).map { |name| ToolView.new(@handle, name) }
        end

        def count
          @handle.call(:tool_count)
        end

        def names
          @handle.call(:tool_list)
        end
      end

      class ToolProxy
        attr_reader :name

        def initialize(handle, name)
          @handle = handle
          @name = name
          @delivery_context = nil
        end

        def execute(arguments)
          @handle.call(:tool_execute, name: @name, arguments: arguments)
        end

        # Persist the context on the actor-side tool immediately, because
        # a later SessionHandle for the same session is a different proxy.
        def delivery_context=(context)
          @delivery_context = context
          @handle.call(:tool_context, name: @name, context: context)
        end

        def delivery_context
          @delivery_context
        end

        # Cron jobs are fired by the CronActor; the agent must not fire
        # them inline in actor mode.
        def scheduler
          nil
        end

        def on_fire(&_block)
          nil
        end

        def has_fire_callback?
          true
        end
      end

      class SkillView
        attr_reader :name, :summary

        def initialize(data)
          @name = data[:name]
          @summary = data[:summary]
          @enabled = data[:enabled]
        end

        def enabled?
          @enabled
        end
      end

      class SkillRegistryView
        def initialize(handle)
          @handle = handle
        end

        def reload!
          @handle.call(:skills_reload)
        end

        def all
          @handle.call(:skills).to_h { |s| [ s[:name], SkillView.new(s) ] }
        end

        def get(name)
          all[name]
        end

        def any?
          !all.empty?
        end

        def count
          all.size
        end
      end
    end
  end
end
