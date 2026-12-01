# frozen_string_literal: true

require "securerandom"
require_relative "../agent"
require_relative "../cancellation"
require_relative "../config"

module Rubot
  module Actors
    class ActorError < StandardError; end

    # Owns a single Agent (and therefore a single Session) inside a Ractor.
    #
    # Requests arrive on the Ractor's default port:
    #   - { type: :message, text:, events:, stream: }   streaming turn
    #   - { type: :request, op:, port:, ... }           synchronous call
    #   - { type: :shutdown }
    #
    # A turn runs on its own thread inside the Ractor (see .serve), so a
    # request sent while one is in flight is answered there and then instead of
    # waiting behind the answer.
    #
    # Responses are messages on the port supplied by the caller. The agent's
    # callbacks are constructed *inside* this Ractor and only capture
    # shareable ports, so no Proc crosses a Ractor boundary.
    #
    # Confirmation replies use a port created *here* and handed to the caller
    # as an `[:control, port]` event: Ractor::Port#receive only works from the
    # Ractor that created the port.
    class SessionActor
      # Which background turn the session is on, and which ones were stopped
      # before they ever got to run.
      #
      # A `:stop` used to carry nothing but itself, so it reached whichever turn
      # happened to be running. A report writes itself through a background turn
      # that waits in the same queue as the reader's message, and its deadline
      # starts when it is *handed over*, not when it begins: a deadline that
      # expired while the reader's own turn was running cancelled that turn, and
      # the report then started afterwards on a freshly started token — past its
      # own deadline, with nobody listening on its port.
      #
      # This is the identity check and nothing else. The cancelling is still
      # `Cancellation`'s: all this decides is whether the stop names the turn that
      # is running (`:cancel`), names one still in the queue (`:queued`, and it
      # never runs) or names neither (`:none`, and the watcher does nothing).
      class TurnLedger
        def initialize
          @mutex = Mutex.new
          @running = nil
          @queued = {}
          @withdrawn = {}
        end

        # A background message has arrived in the actor and is about to be
        # queued. The window this closes is the one a stop would otherwise arrive
        # in: without it, a turn stopped while queued is indistinguishable from a
        # turn that finished, and it would run anyway.
        def submit(id)
          return if id.nil?

          @mutex.synchronize { @queued[id] = true }
        end

        # The runner is about to run this turn. False means it was stopped while
        # it waited and must not run at all.
        def begin(id)
          return true if id.nil?

          @mutex.synchronize do
            @queued.delete(id)
            if @withdrawn.delete(id)
              false
            else
              @running = id
              true
            end
          end
        end

        def finish(id)
          return if id.nil?

          @mutex.synchronize { @running = nil if @running == id }
        end

        # What a stop of `id` is for. Nil is the reader's own stop: it names no
        # turn, so it reaches whatever is running, exactly as it always did.
        def stop(id)
          return :cancel if id.nil?

          @mutex.synchronize do
            if @running == id
              :cancel
            elsif @queued.key?(id)
              @queued.delete(id)
              @withdrawn[id] = true
              :queued
            else
              :none
            end
          end
        end
      end

      attr_reader :ractor, :session_id, :stop_port

      # mcp_servers is the MCP server definitions read in the main Ractor and
      # handed over as plain data: the session database never crosses into
      # this Ractor, and a definition is a hash rather than an object.
      def initialize(config_data:, config_path:, session_id:, cron_actor: nil, persona: nil,
                     store_port: nil, mcp_servers: nil)
        @session_id = session_id.to_s

        # The stop port has to be created inside the Ractor (only the creating
        # Ractor may receive from it) and handed back before this constructor
        # returns, so a /stop can reach a busy actor without queueing behind
        # the turn it is meant to stop.
        bootstrap = Ractor::Port.new

        @ractor = Ractor.new(
          {
            config_data: config_data,
            config_path: config_path,
            session_id: @session_id,
            cron_actor: cron_actor,
            persona: persona,
            store_port: store_port,
            mcp_servers: mcp_servers
          },
          bootstrap,
          name: "rubot-session-#{@session_id}"
        ) do |args, boot|
          stop_port = Ractor::Port.new
          cancellation = Rubot::Cancellation.new
          # Which background turn is running, shared by the watcher (which
          # receives the stops) and the runner (which runs the turns).
          ledger = TurnLedger.new
          # The watcher starts before the agent exists so a stop or a steer
          # can land during construction instead of queueing behind it.
          agent = nil

          watcher = Thread.new do
            loop do
              signal = stop_port.receive
              break if signal == :shutdown

              if signal.is_a?(Array) && signal[0] == :steer
                agent&.steer(signal[1])
              elsif signal.is_a?(Array) && signal[0] == :stop
                # A stop that names a turn stops that turn or nothing: cancelling
                # the token here would end whichever turn is running, which is
                # how a report deadline used to kill the reader's own turn.
                cancellation.cancel! if ledger.stop(signal[1]) == :cancel
              else
                cancellation.cancel!
              end
            end
          rescue Ractor::ClosedError
            nil
          end

          boot << stop_port

          config = Config.from_data(args[:config_data], config_path: args[:config_path])
          agent = Agent.new(
            config: config,
            session_id: args[:session_id],
            persona: args[:persona],
            archive: args[:store_port] && Rubot::StoreClient.new(args[:store_port]),
            mcp_servers: args[:mcp_servers]
          )
          agent.cancellation = cancellation
          agent.cron_ractor = args[:cron_actor] if args[:cron_actor]
          SessionActor.serve(agent, args[:session_id], stop_port: stop_port, watcher: watcher,
                             ledger: ledger)
        end

        @stop_port = bootstrap.receive
        bootstrap.close
      end

      # Runs inside the Ractor.
      def self.serve(agent, session_id, stop_port: nil, watcher: nil, ledger: nil)
        # Turns run on a thread of their own. The loop below must stay free to
        # answer requests: with the turn inlined here, every /command sent
        # while it ran sat in the Ractor's inbox until the answer was done.
        #
        # Still one turn at a time, exactly as before: a second message waits
        # in this queue until the first one finishes.
        turns = Queue.new
        # One line per actor, so the log can answer the question a stuck turn
        # raises first: did this conversation get a second actor, and which of
        # them did the message go to.
        warn "[actor] serve #{session_id} in #{Ractor.current.object_id}" if Rubot.debug?
        runner = Thread.new do
          loop do
            msg = turns.pop
            break if msg == :shutdown

            warn "[actor] runner picked #{msg.is_a?(Hash) ? msg[:type].inspect : msg.inspect}" if Rubot.debug?
            if ledger && msg.is_a?(Hash) && msg[:type] == :background && !ledger.begin(msg[:id])
              # Stopped while it waited: the turn is withdrawn, not run. Its
              # caller is told, because a message nobody answers leaves a thread
              # blocked on an event port for good — and a caller that gave up
              # already has a closed port, which is what `emit_event` swallows.
              warn "[actor] withdrew background turn #{msg[:id].inspect} for #{session_id}"
              emit_event(msg[:events], [ :error, "Rubot::Cancelled",
                                        "background turn withdrawn before it started" ])
              next
            end
            begin
              handle_message(agent, msg, ledger: ledger)
            rescue StandardError => e
              # handle_message reports its own errors; this only keeps a
              # surprise from killing the thread that later turns need.
              msg[:events] << [ :error, e.class.name, e.message, Array(e.backtrace).first(5) ]
            end
          end
        end

        loop do
          msg = Ractor.receive
          warn "[actor] serve recv #{msg[:type].inspect}" if Rubot.debug?
          case msg[:type]
          when :message
            turns << msg
          when :background
            # Registered before it is queued, so a stop that arrives while it
            # waits finds it instead of mistaking it for a turn that is gone.
            ledger&.submit(msg[:id])
            turns << msg
          when :request
            handle_request(agent, session_id, msg)
          when :shutdown
            turns << :shutdown
            runner.join(2)
            break
          end
        end
      ensure
        # Closing the port wakes the watcher (Ractor::ClosedError) on shutdown.
        stop_port&.close
        watcher&.join(1)
      end

      def self.handle_message(agent, msg, ledger: nil)
        events = msg[:events]

        return handle_background(agent, msg, ledger: ledger) if msg[:type] == :background

        # Ractor::Port#receive is only allowed in the Ractor that created the
        # port, so the confirmation channel is created here and sent to the
        # caller (which may only send on it).
        control = Ractor::Port.new
        events << [ :control, control ]

        callbacks = {
          on_assistant_text: ->(text) { events << [ :assistant_text, text ] },
          on_reasoning: ->(text) { events << [ :thinking, text ] },
          on_tool_call: ->(name, args, snapshot) { events << [ :tool_started, name, args, snapshot ] },
          on_tool_result: ->(name, result, ui_diff) { events << [ :tool_finished, name, result, ui_diff ] },
          on_progress: ->(round, tool_count) { events << [ :progress, round, tool_count ] },
          # Live cost/cache/context, computed inside the Ractor so the caller
          # never has to ask a busy actor for it.
          on_usage: ->(report) { events << [ :usage, report ] },
          on_subagent: ->(info) { events << [ :subagent, info ] },
          # A delegated run the channel is expected to execute. It travels as
          # plain data for the same reason every other event does, and the
          # parent turn carries on without waiting for it.
          on_delegate: ->(request) { events << [ :delegate, request ] },
          # A loop the channel is expected to work, on the same terms: plain
          # data on its way to the main Ractor, while the turn carries on
          # without waiting for an iteration it did not run.
          on_loop: ->(request) { events << [ :loop, request ] },
          on_compaction: ->(result) { events << [ :compaction, result ] },
          on_compaction_start: -> { events << [ :compaction_start ] },
          on_compaction_failed: -> { events << [ :compaction_failed ] },
          # A line the reader should see about work rubot could not offer in
          # full — an MCP server that is unset, unreachable or withheld. It is
          # an event of its own so the channel can place it, and dropping it
          # (a channel with nowhere to show it) never touches the turn.
          on_notice: ->(text) { events << [ :notice, text ] },
          on_steer: ->(text) { events << [ :steered, text ] },
          on_stopped: -> { events << [ :stopped ] },
          on_confirm: lambda do |name, args, reason|
            id = SecureRandom.hex(6)
            events << [ :confirm, id, name, args, reason ]
            loop do
              reply = control.receive
              next unless reply[0] == :confirm_result
              next unless reply[1] == id
              break reply[2]
            end
          end,
          # A question from the ask_user tool. Same shape as the confirmation
          # above and for the same reason: the reader is on the other side of
          # the actor, so the call block here until the channel answers it.
          on_ask: lambda do |payload|
            id = SecureRandom.hex(6)
            events << [ :ask, id, payload ]
            loop do
              reply = control.receive
              next unless reply[0] == :ask_result
              next unless reply[1] == id
              break reply[2]
            end
          end,
          stream: msg.fetch(:stream, true)
        }

        response = if msg.fetch(:stream, true)
          agent.process(msg[:text], **callbacks) { |chunk| events << [ :chunk, chunk ] }
        else
          agent.process(msg[:text], **callbacks)
        end

        # The round cap the turn reached, when it reached one, rides out with the
        # answer: a loop iteration's ceiling is a fact about what stopped it, and
        # only the agent knows it. Nil for an ordinary turn, which is what the
        # reader on the other side then finds. The context ceiling travels the
        # same way, for the same reason: the run writes it into the loop's log.
        round_cap = agent.respond_to?(:last_round_cap) ? agent.last_round_cap : nil
        context_ceiling = agent.respond_to?(:last_context_ceiling) ? agent.last_context_ceiling : nil
        events << [ :done, response, { round_cap: round_cap, context_ceiling: context_ceiling } ]
      rescue StandardError => e
        events << [ :error, e.class.name, e.message, Array(e.backtrace).first(5) ]
      ensure
        control&.close
      end

      # A turn the reader did not speak, run inside the Ractor that owns the
      # session. Its answer comes back as `[:chunk, text]` events while it is
      # being written and `[:done, response]` at the end, so a channel can show
      # it arriving instead of waiting for the whole thing.
      #
      # Every write is guarded: a channel that gave up on the answer closes the
      # port, and a turn that finishes late must not take the actor's thread with
      # it — the next prompt of that conversation would have nothing to run on.
      def self.handle_background(agent, msg, ledger: nil)
        events = msg[:events]
        warn "[actor] background turn in #{Ractor.current.object_id}" if Rubot.debug?
        # A background turn is stoppable like any other. Without this the token
        # was never running for one, so a `:stop` on the port reached
        # `Cancellation#cancel!` with nothing to cancel and the turn kept going
        # to the end of its own deadline — while its actor, which serves one
        # turn at a time, held the conversation. The channel's deadline for a
        # report depends on this (see Web::Reports#deliver_report).
        #
        # The token is taken here and not inside Agent#process_background: a
        # `process_cron` request is answered on this Ractor's own thread while a
        # turn may be running on another, and a second `start!` there would clear
        # the token of the turn actually in flight.
        token = agent.cancellation.start!
        Thread.current[:rubot_cancellation] = token
        begin
          response = agent.process_background(
            msg[:text],
            label: msg[:label].to_s,
            fresh: msg[:fresh] ? true : false,
            tools: msg.fetch(:tools, true),
            # A background turn may be a job with a cap of its own (see
            # Web::Subagents::ACTING_REPORT_MAX_ROUNDS); nil keeps the agent's
            # ceiling.
            max_rounds: msg[:max_rounds]
          ) { |text| emit_event(events, [ :chunk, text ]) }

          emit_event(events, [ :done, response ])
        ensure
          Thread.current[:rubot_cancellation] = nil
          token.finish!
          # After the token: a stop that names this turn and arrives in that
          # window must not cancel a turn that is already over.
          ledger&.finish(msg[:id])
        end
      rescue StandardError => e
        emit_event(events, [ :error, e.class.name, e.message, Array(e.backtrace).first(5) ])
      end

      def self.emit_event(events, event)
        events << event
      rescue Ractor::ClosedError
        nil
      end

      def self.handle_request(agent, session_id, msg)
        value = case msg[:op]
        when :info                 then agent.startup_info
        when :usage_report         then agent.usage_report
        when :opencode_usage       then agent.opencode_usage
        when :models               then agent.config.models
        when :provider_models      then agent.provider_models
        when :model_entry          then agent.config.model_entry_by_name(msg[:name])
        when :active_model_entry   then agent.config.active_model_entry
        when :workspace            then agent.config.workspace
        when :external_editor      then agent.config.external_editor
        when :active_model_name    then agent.active_model_name
        when :active_model_preset  then agent.active_model_preset
        when :model_presets        then agent.model_presets
        when :use_model_preset     then agent.use_model_preset(msg[:name], preset: msg[:preset])
        when :provider_name        then agent.provider.name
        when :session_id           then session_id
        when :message_count        then agent.session.message_count
        when :session_model_override then agent.session.model_override
        when :model_preset        then agent.session.model_preset
        when :auto_approve        then agent.auto_approve?
        when :set_auto_approve    then agent.auto_approve = msg[:value]
        when :forced_skill         then agent.session.forced_skill
        when :use_model            then agent.use_model(msg[:name])
        when :use_thinking         then agent.use_thinking(msg[:level])
        when :session_thinking     then agent.session.thinking_level
        when :thinking_level       then agent.thinking_level
        when :persona              then agent.persona_info
        when :set_persona          then agent.set_persona(msg[:persona])
        when :clear_session        then agent.clear_session
        when :compact_session      then agent.compact_session
        when :repin_prompt         then agent.repin_system_prompt
        when :context_window       then agent.context_window_tokens
        when :estimated_context    then agent.estimated_context_tokens
        when :tool_list            then agent.tools.all.map(&:name)
        when :tool_count           then agent.tools.count
        when :tool_description     then agent.tools.get(msg[:name])&.description.to_s
        when :tool_execute         then agent.execute_tool(msg[:name], msg[:arguments])
        when :tool_context         then set_tool_context(agent, msg[:name], msg[:context])
        when :soul_enabled         then agent.soul.enabled?
        when :soul_content         then agent.soul.to_s
        when :memory_enabled       then agent.memory.enabled?
        when :memory_read          then agent.memory.read
        when :agents_enabled       then agent.agents_file.enabled?
        when :agents_raw           then agent.agents_file.raw
        when :skills               then skill_list(agent)
        when :skills_reload        then reload_skills(agent)
        when :set_forced_skill     then set_forced_skill(agent, msg[:name])
        when :clear_forced_skill   then clear_forced_skill(agent)
        when :process_cron         then agent.process_cron(msg[:text], fresh: msg[:fresh] ? true : false)
        when :set_session_title    then agent.set_session_title(msg[:title])
        when :flush_learning       then agent.flush_learning
        else
          raise ArgumentError, "Unknown session request: #{msg[:op].inspect}"
        end

        msg[:port] << [ :ok, value ]
      rescue StandardError => e
        msg[:port] << [ :error, "#{e.class}: #{e.message}" ]
      end

      def self.set_tool_context(agent, name, context)
        tool = agent.tools.get(name)
        tool.delivery_context = context if tool.respond_to?(:delivery_context=)
        nil
      end

      def self.skill_list(agent)
        agent.skill_registry.all.values.map do |skill|
          { name: skill.name, summary: skill.summary, enabled: skill.enabled? }
        end
      end

      def self.reload_skills(agent)
        agent.skill_registry.reload!
        nil
      end

      def self.set_forced_skill(agent, name)
        agent.skill_registry.reload!
        skill = agent.skill_registry.get(name)
        return false unless skill && skill.enabled?

        agent.session.forced_skill = name
        agent.session.save!
        true
      end

      def self.clear_forced_skill(agent)
        return false if agent.session.forced_skill.nil?

        agent.session.forced_skill = nil
        agent.session.save!
        true
      end

      def shutdown
        @ractor.send({ type: :shutdown })
        @ractor.join
      rescue Ractor::ClosedError, Ractor::RemoteError
        nil
      end
    end
  end
end
