# frozen_string_literal: true

# realuptime-errors: zero-dependency Ruby error tracking SDK for RealUptime
# Errors (the internal-docs repo's errors-plan.md, Linear REA-255).
#
# One wire contract with the JS and Python SDKs (errors-js/types.ts);
# the shared scrub vectors (scrub-vectors.json, vendored into this gem and
# asserted byte-identical to errors-js/scrub-vectors.json) pin all
# three SDKs and the server's second net to identical scrubbing. Ruby
# standard library only (json, net/http, uri, time, rbconfig): this code
# runs inside customer processes and its dependency graph must be
# auditable at a glance, enforced by test/wire_contract_test.rb.
#
# Contract with the host app, non-negotiable: THIS SDK NEVER RAISES out of
# a public method. A broken SDK logs once and goes quiet; an error tracker
# that crashes the app it watches is worse than none.
#
# Usage:
#
#   require "realuptime/errors"
#   Realuptime::Errors.init(dsn: "https://ingest.realuptime.io/api/errors/v1/ingest/rue_...",
#                           release: "v2.4.1", environment: "production")
#   ...
#   Realuptime::Errors.capture_exception(error)
#
# Rack:    use Realuptime::Errors::RackMiddleware
# Rails:   require "realuptime/errors/rails"   (Railtie installs everything)
# Sidekiq: require "realuptime/errors/sidekiq"; Realuptime::Errors::Sidekiq.install

require "fiber"
require "rbconfig"
require "securerandom"
require "realuptime/errors/version"
require "realuptime/errors/scrub"

module Realuptime
  module Errors
    # Mirrored from errors-js/types.ts and pinned by
    # test/wire_contract_test.rb.
    MAX_EVENTS_PER_BATCH = 50
    MAX_MESSAGE_LENGTH = 4000
    MAX_FRAMES_PER_EVENT = 50
    MAX_STRING_LENGTH = 512
    MAX_BREADCRUMBS_PER_EVENT = 20
    MAX_BREADCRUMB_DATA_ENTRIES = 10
    BUFFER_MAX = 200

    # v2 caps (REA-182), mirrored from errors-js/types.ts.
    MAX_TAGS_PER_EVENT = 20
    MAX_CONTEXT_ENTRIES = 20
    MAX_CONTEXT_KEY_LENGTH = 64
    MAX_LOCAL_VARS_PER_FRAME = 20
    MAX_LOCAL_VAR_LENGTH = 256

    SEND_TIMEOUT_S = 10.0
    # The longest the end of a program waits for its last reports.
    EXIT_LIMIT_S = 3.0
    # The intake's body limit (maxErrorsIngestBodyBytes in its
    # errors_parse.go). Checked before sending because the intake refuses a
    # declared length without reading the body, which Net::HTTP reports as a
    # broken pipe, not as a 413.
    MAX_BATCH_BYTES = 16 * 1024 * 1024
    BACKOFF_START_S = 5.0
    BACKOFF_MAX_S = 300.0

    SCRUBBED = Scrub::SCRUBBED

    USER_KEYS = %w[id email username].freeze

    # The user, tags, context and breadcrumbs of one unit of work. Bounded at
    # WRITE time so a long-lived scope cannot grow without limit; the eviction
    # count rides every event as breadcrumbsDropped.
    #
    # While `shared` is set, everything that holds this scope reads and writes
    # this one object. In every other case a write goes to a copy that only
    # the writing thread or fiber sees.
    class Scope
      attr_reader :state, :lock
      attr_accessor :breadcrumbs, :breadcrumbs_evicted, :user, :tags, :context, :shared, :wraps_job,
                    :streaming

      def initialize(state, source = nil, shared: false)
        @state = state
        @lock = Mutex.new
        @shared = shared
        @breadcrumbs = []
        @breadcrumbs_evicted = 0
        @user = nil
        @tags = {}
        @context = {}
        source&.lock&.synchronize do
          @breadcrumbs = source.breadcrumbs.dup
          @breadcrumbs_evicted = source.breadcrumbs_evicted
          @user = source.user
          @tags = source.tags.dup
          @context = source.context.dup
        end
      end

      def activate
        previous = Thread.current[SCOPE_KEY]
        Thread.current[SCOPE_KEY] = self
        yield
      ensure
        Thread.current[SCOPE_KEY] = previous
      end
    end

    # Everything init() keeps. `defaults` holds the tags and context set at
    # startup, which every scope starts with.
    class State
      attr_reader :dsn, :release, :environment, :allow_fields, :transport, :device, :defaults

      def initialize(dsn:, release:, environment:, allow_fields:, transport:, device:)
        @dsn = dsn
        @release = release
        @environment = environment
        @allow_fields = allow_fields
        @transport = transport
        @device = device
        @defaults = Scope.new(self)
      end
    end

    SCOPE_KEY = :__realuptime_errors_scope
    SCOPE_ENV_KEY = "realuptime.errors.scope"
    LOADING_FIBER = Fiber.current
    private_constant :LOADING_FIBER

    @state = nil
    @at_exit_installed = false
    @report_at_exit = false

    class << self
      # Initializes the SDK. Safe to call twice (last call wins); a missing
      # DSN logs once and stays inert. Never raises.
      #
      #   dsn                 the project's ingest URL (required)
      #   release             e.g. a git SHA or version tag
      #   environment         e.g. "production"
      #   allow_fields        per-field opt-back-in: lowercased header names
      #                       ("x-request-id") and the dotted identity names
      #                       "user.email" / "user.username". Never a global
      #                       switch.
      #   capture_unhandled   installs an at_exit hook that reports the
      #                       exception a process is dying from, unless
      #                       capture_exception already did (default on)
      #   send_device_info    runtime/platform facts about THIS process,
      #                       never hostname or IP (default on)
      #   background          deliver on a background thread (default on);
      #                       false delivers inline on every capture
      #
      # Keyword seams opener:/now:/log: exist for tests.
      def init(dsn: nil, release: nil, environment: nil, allow_fields: nil, capture_unhandled: true,
               send_device_info: true, background: true, opener: nil, now: nil, log: nil)
        unless dsn.is_a?(String) && !dsn.empty?
          safe_log(log, "[realuptime-errors] init called without a dsn; error reporting is disabled.")
          return nil
        end
        transport = Transport.new(dsn, opener: opener, now: now, log: log, background: background)
        @state = State.new(
          dsn: dsn,
          release: release,
          environment: environment,
          allow_fields: Array(allow_fields).map(&:to_s),
          transport: transport,
          device: send_device_info ? detect_device : nil
        )
        @report_at_exit = true if capture_unhandled
        install_at_exit
        nil
      rescue StandardError => e
        safe_log(log, "[realuptime-errors] init failed: #{e.class}: #{e.message}")
        nil
      end

      def initialized?
        !@state.nil?
      end

      # Reports an exception. Never raises. user/tags/context are per-capture
      # overrides merged OVER the sticky scope set by set_user/set_tag/
      # set_context.
      def capture_exception(exc, request: nil, fingerprint: nil, release: nil, environment: nil,
                            user: nil, tags: nil, context: nil)
        state = @state
        return nil if state.nil?

        event = if exc.is_a?(Exception)
                  message = exc.message.to_s
                  message = exc.class.name.to_s if message.empty?
                  build_event(message, exc.class.name.to_s, frames_from_exception(exc),
                              request: request, fingerprint: fingerprint, release: release,
                              environment: environment, user: user, tags: tags, context: context)
                else
                  build_event(exc.to_s, nil, nil, request: request, fingerprint: fingerprint,
                                                  release: release, environment: environment,
                                                  user: user, tags: tags, context: context)
                end
        state.transport.enqueue(Scrub.scrub_event(event, state.allow_fields))
        mark_captured(exc) if exc.is_a?(Exception)
        nil
      rescue StandardError => e
        safe_log(nil, "[realuptime-errors] capture_exception failed: #{e.class}: #{e.message}")
        nil
      end

      # Reports a plain message. Never raises.
      def capture_message(message, request: nil, fingerprint: nil, release: nil, environment: nil,
                          user: nil, tags: nil, context: nil)
        state = @state
        return nil if state.nil?

        event = build_event(message.to_s, nil, nil, request: request, fingerprint: fingerprint,
                                                    release: release, environment: environment,
                                                    user: user, tags: tags, context: context)
        state.transport.enqueue(Scrub.scrub_event(event, state.allow_fields))
        nil
      rescue StandardError
        nil
      end

      # Runs the block as one unit of work with its own user, tags, context
      # and breadcrumbs. A request that already belongs to one (env) keeps it.
      # inherit starts from what the unit around it has set; the first such block
      # inside a wraps_job unit is the same job and keeps its scope. Used by
      # the Rack, Rails and Sidekiq integrations.
      def isolate(env: nil, inherit: false, wraps_job: false)
        running = env[SCOPE_ENV_KEY] if env
        return running.activate { yield } if running&.shared

        scope = open_scope(env, inherit, wraps_job)
        return yield if scope.nil?

        begin
          scope.activate { yield }
        ensure
          scope.shared = false unless scope.streaming
        end
      end

      # Records one breadcrumb onto the current request's, job's or thread's
      # bounded trail. Rides the NEXT captured
      # event, newest last, at most MAX_BREADCRUMBS_PER_EVENT; older entries
      # are evicted and the eviction count rides as breadcrumbsDropped.
      def add_breadcrumb(message, category: nil, data: nil)
        state = @state
        return nil if state.nil? || !message.is_a?(String)

        crumb_data = nil
        if data.is_a?(Hash)
          crumb_data = {}
          data.first(MAX_BREADCRUMB_DATA_ENTRIES).each do |name, value|
            crumb_data[clip(name.to_s, MAX_STRING_LENGTH)] = clip(value, MAX_STRING_LENGTH) if value.is_a?(String)
          end
        end
        crumb = {
          "timestamp" => iso_time(now_f),
          "category" => category.is_a?(String) ? clip(category, 100) : nil,
          "message" => clip(message, MAX_STRING_LENGTH),
          "data" => crumb_data
        }
        change_scope(state) do |scope|
          scope.breadcrumbs << crumb
          if scope.breadcrumbs.length > MAX_BREADCRUMBS_PER_EVENT
            scope.breadcrumbs.shift
            scope.breadcrumbs_evicted += 1
          end
        end
        nil
      rescue StandardError
        nil
      end

      # Sticky identity applied to every subsequent event of the current
      # request, job or thread; nil clears it.
      # Only id / email / username are carried. email and username are
      # "[scrubbed]" before serialization unless the matching allow_fields
      # entry is set. Never raises.
      def set_user(user)
        state = @state
        return nil if state.nil?

        next_user = nil
        if user.is_a?(Hash)
          next_user = {}
          USER_KEYS.each do |key|
            value = user[key] || user[key.to_sym]
            next_user[key] = clip(value, MAX_STRING_LENGTH) if value.is_a?(String)
          end
          next_user = nil if next_user.empty?
        end
        change_scope(state) { |scope| scope.user = next_user }
        nil
      rescue StandardError
        nil
      end

      # One sticky tag on the current request, job or thread; nil removes it.
      # A tag set at startup, on the main thread, applies everywhere. Tags
      # past MAX_TAGS_PER_EVENT are
      # ignored rather than evicting an existing one. Never raises.
      def set_tag(key, value)
        state = @state
        return nil if state.nil?

        key = key.to_s
        return nil if key.empty?

        name = clip(key, MAX_CONTEXT_KEY_LENGTH)
        change_scope(state, everywhere: true) do |scope|
          if value.nil?
            scope.tags.delete(name)
          elsif value.is_a?(String)
            unless !scope.tags.key?(name) && scope.tags.length >= MAX_TAGS_PER_EVENT
              scope.tags[name] = clip(value, MAX_STRING_LENGTH)
            end
          end
        end
        nil
      rescue StandardError
        nil
      end

      def set_tags(tags)
        return nil unless tags.is_a?(Hash)

        tags.each { |name, value| set_tag(name, value) }
        nil
      rescue StandardError
        nil
      end

      # One sticky custom-context entry, or a whole Hash merged in.
      # set_context(nil) clears everything. It applies where set_tag applies.
      # Never raises.
      def set_context(key, value = nil)
        state = @state
        return nil if state.nil?

        if key.nil?
          change_scope(state, everywhere: true) { |scope| scope.context.clear }
          return nil
        end
        if key.is_a?(Hash)
          key.each { |name, entry| set_context(name, entry) }
          return nil
        end
        key = key.to_s
        return nil if key.empty?

        name = clip(key, MAX_CONTEXT_KEY_LENGTH)
        change_scope(state, everywhere: true) do |scope|
          if value.nil?
            scope.context.delete(name)
          elsif value.is_a?(String)
            unless !scope.context.key?(name) && scope.context.length >= MAX_CONTEXT_ENTRIES
              scope.context[name] = clip(value, MAX_STRING_LENGTH)
            end
          end
        end
        nil
      rescue StandardError
        nil
      end

      # Delivers anything buffered and returns when that is done, or after
      # SEND_TIMEOUT_S. Never raises.
      def flush
        @state&.transport&.flush
        nil
      rescue StandardError
        nil
      end

      # Test seam: drops state and stops the delivery thread.
      def close
        state = @state
        @state = nil
        state&.transport&.close
        nil
      rescue StandardError
        nil
      end

      # What ends a program or a worker thread on purpose, such as a server's
      # SIGTERM, Ctrl-C or Sidekiq::Shutdown, is not an error.
      def asked_to_stop?(error)
        error.is_a?(SystemExit) || error.is_a?(SignalException)
      end

      # Exposed for tests and adapters.
      def transport
        @state&.transport
      end

      # Builds one wire event (string-keyed Hash). v2 fields are emitted only
      # when NON-EMPTY, so an integration that never touches the v2 API keeps
      # producing byte-identical v1 payloads.
      def build_event(message, exception_type, frames, request: nil, fingerprint: nil, release: nil,
                      environment: nil, user: nil, tags: nil, context: nil)
        state = @state
        breadcrumbs = nil
        breadcrumbs_dropped = 0
        scope_user = nil
        scope_tags = {}
        scope_context = {}
        device = nil
        if state
          scope = Scope.new(state, current_scope(state) || state.defaults)
          breadcrumbs = scope.breadcrumbs unless scope.breadcrumbs.empty?
          breadcrumbs_dropped = scope.breadcrumbs_evicted
          scope_user = scope.user.dup if scope.user
          scope_tags = scope.tags
          scope_context = scope.context
          device = state.device.dup if state.device
        end
        event = {
          "occurredAt" => iso_time(now_f),
          "message" => clip(message.to_s, MAX_MESSAGE_LENGTH),
          "exceptionType" => exception_type ? clip(exception_type, MAX_STRING_LENGTH) : nil,
          "release" => release || state&.release,
          "environment" => environment || state&.environment,
          "frames" => frames,
          "request" => normalize_request(request),
          "fingerprint" => fingerprint,
          "breadcrumbs" => breadcrumbs,
          "breadcrumbsDropped" => breadcrumbs_dropped,
          # Kept when a batch is sent again, so the intake can tell a repeat
          # from a new event (REA-2348).
          "eventId" => SecureRandom.uuid
        }
        merged_user = scope_user
        if user.is_a?(Hash)
          merged_user = (scope_user || {}).dup
          USER_KEYS.each do |key|
            value = user[key] || user[key.to_sym]
            merged_user[key] = clip(value, MAX_STRING_LENGTH) if value.is_a?(String)
          end
        end
        event["user"] = merged_user if merged_user && !merged_user.empty?
        merged_tags = scope_tags.merge(bounded_map(tags, MAX_TAGS_PER_EVENT))
        event["tags"] = merged_tags unless merged_tags.empty?
        merged_context = scope_context.merge(bounded_map(context, MAX_CONTEXT_ENTRIES))
        event["context"] = merged_context unless merged_context.empty?
        event["device"] = device if device
        event
      end

      # Wire frames from a Ruby exception, innermost first (Ruby's own
      # backtrace order), capped at MAX_FRAMES_PER_EVENT. inApp is a
      # best-effort guess: not under a gems directory, not the Ruby stdlib,
      # not an <internal:...> frame.
      def frames_from_exception(exc)
        locations = exc.backtrace_locations
        frames = if locations
                   locations.first(MAX_FRAMES_PER_EVENT).map do |loc|
                     path = loc.absolute_path || loc.path || ""
                     {
                       "file" => clip(path, MAX_STRING_LENGTH),
                       "function" => loc.label ? clip(loc.label, MAX_STRING_LENGTH) : nil,
                       "line" => loc.lineno,
                       "inApp" => in_app?(path)
                     }
                   end
                 else
                   (exc.backtrace || []).first(MAX_FRAMES_PER_EVENT).map { |line| parse_backtrace_line(line) }
                 end
        frames.empty? ? nil : frames
      rescue StandardError
        nil
      end

      def in_app?(path)
        return false if path.empty? || path.start_with?("<internal:")
        return false if path.include?("/gems/") || path.include?("/bundler/gems/")

        rubylib = RbConfig::CONFIG["rubylibdir"]
        return false if rubylib && !rubylib.empty? && path.start_with?(rubylib)

        true
      end

      private

      def current_scope(state)
        scope = Thread.current[SCOPE_KEY]
        scope if scope && scope.state.equal?(state)
      end

      # Applies the block to the current scope. everywhere also applies it to
      # the defaults of every other scope when the caller is startup code.
      def change_scope(state, everywhere: false, &change)
        scope = current_scope(state)
        unless scope&.shared
          scope = Scope.new(state, scope || state.defaults)
          Thread.current[SCOPE_KEY] = scope
          state.defaults.lock.synchronize { change.call(state.defaults) } if everywhere && startup?
        end
        scope.lock.synchronize { change.call(scope) }
      end

      # The main thread, outside a fiber that a scheduler or an Enumerator runs.
      # Ruby before 3.2 doesn't tell all of those apart, so there it is the
      # fiber that loaded this file.
      def startup?
        return false unless Thread.current == Thread.main

        RUBY_VERSION.to_f >= 3.2 ? Fiber.blocking? : Fiber.current.equal?(LOADING_FIBER)
      end

      def open_scope(env, inherit, wraps_job)
        state = @state
        return nil if state.nil?

        outer = current_scope(state) if inherit
        outer = nil unless outer&.shared
        if outer&.wraps_job && !wraps_job
          outer.wraps_job = false
          return nil
        end
        scope = Scope.new(state, outer || state.defaults, shared: true)
        scope.wraps_job = wraps_job
        env[SCOPE_ENV_KEY] = scope if env
        scope
      rescue StandardError
        nil
      end

      def parse_backtrace_line(line)
        match = /\A(.*?):(\d+)(?::in [`'](.*)')?\z/.match(line.to_s)
        if match
          { "file" => clip(match[1], MAX_STRING_LENGTH), "function" => match[3] ? clip(match[3], MAX_STRING_LENGTH) : nil,
            "line" => match[2].to_i, "inApp" => in_app?(match[1]) }
        else
          { "file" => clip(line.to_s, MAX_STRING_LENGTH), "function" => nil, "line" => nil, "inApp" => false }
        end
      end

      # v2: the runtime facts, read out of this process. Never the hostname,
      # the local IP or a container id.
      def detect_device
        device = {
          "runtime" => "ruby",
          "runtimeVersion" => RUBY_VERSION.to_s,
          "platform" => clip(RbConfig::CONFIG["host_os"].to_s, MAX_STRING_LENGTH)
        }
        arch = RbConfig::CONFIG["host_cpu"]
        device["arch"] = clip(arch.to_s, MAX_STRING_LENGTH) if arch && !arch.to_s.empty?
        device
      rescue StandardError
        nil
      end

      def mark_captured(exc)
        exc.instance_variable_set(:@__realuptime_captured, exc.object_id)
      rescue StandardError
        nil
      end

      # Whether the error the process dies from was reported before: this very
      # object, or the one it wraps.
      def already_captured?(exc)
        until exc.nil?
          return true if exc.instance_variable_defined?(:@__realuptime_captured) &&
                         exc.instance_variable_get(:@__realuptime_captured) == exc.object_id

          exc = wraps_cause?(exc) ? exc.cause : nil
        end
        false
      rescue StandardError
        false
      end

      # Ruby gives every error raised in a rescue a cause, a new failure in
      # there too. A wrapper is raised by the code of a method that was running
      # when the cause was rescued, or by a block in it. A new error raised
      # right there looks the same and is taken for one; an error from a method
      # called there is a different one and gets its own report.
      def wraps_cause?(exc)
        return false if exc.cause.nil?

        frames = exc.backtrace_locations
        return exc.backtrace == exc.cause.backtrace if frames.nil?
        return false if raised_by_ruby?(exc)

        rescuer = rescuer_index(frames, exc.cause.backtrace_locations || [])
        index = 0
        while index < rescuer
          index = enclosing_index(frames, index)
          return false if index.nil?
        end
        true
      end

      # Where the method that rescued the cause stands in the backtrace. The
      # calls outside it are the same in both. Until Ruby 3.3 a rescue has a
      # frame of its own right before it. Without one it is the first frame,
      # from the outside, that has moved on.
      def rescuer_index(frames, cause_frames)
        shared = 0
        shared += 1 while shared < frames.length && shared < cause_frames.length &&
                          same_call?(frames[-1 - shared], cause_frames[-1 - shared])
        first = frames.length - shared
        marked = ((first - 1)...frames.length).find do |index|
          index.positive? && frames[index - 1].label.start_with?("rescue in ", "ensure in ") &&
            same_method?(frames[index], cause_frames[index - frames.length])
        end
        return marked if marked

        first.positive? && same_method?(frames[first - 1], cause_frames[-1 - shared]) ? first - 1 : first
      end

      def same_method?(one, other)
        !other.nil? && one.path == other.path && one.label == other.label
      end

      def same_call?(one, other)
        same_method?(one, other) && one.lineno == other.lineno && call_node(one) == call_node(other)
      end

      # Tells two calls on one line apart, where Ruby can.
      def call_node(frame)
        return nil unless defined?(::RubyVM::AbstractSyntaxTree) &&
                          ::RubyVM::AbstractSyntaxTree.respond_to?(:node_id_for_backtrace_location)

        ::RubyVM::AbstractSyntaxTree.node_id_for_backtrace_location(frame)
      end

      # The frame of the code that a block or a rescue is written in, or nil
      # for a method, which starts a call of its own.
      def enclosing_index(frames, index)
        inner = frames[index]
        outer = ((index + 1)...frames.length).find do |i|
          frames[i].path == inner.path && frames[i].base_label == inner.base_label
        end
        outer if outer && (nesting(frames[outer]) <=> nesting(inner)).negative?
      end

      def nesting(frame)
        blocks = frame.label[/\bblock \((\d+) levels\) in /, 1] || (frame.label =~ /\bblock in / ? 1 : 0)
        [blocks.to_i, frame.label.scan(/\b(?:rescue|ensure) in /).length]
      end

      # The errors Ruby raises without a method call of its own in the
      # backtrace, and everything outside StandardError, such as a signal.
      def raised_by_ruby?(exc)
        case exc
        when NameError, FrozenError, LocalJumpError, TypeError then true
        when StandardError then defined?(::NoMatchingPatternError) ? exc.is_a?(::NoMatchingPatternError) : false
        else true
        end
      end

      def install_at_exit
        return if @at_exit_installed

        @at_exit_installed = true
        ExitBang.install
        at_exit do
          begin
            error = $!
            if @report_at_exit && error.is_a?(Exception) && !asked_to_stop?(error) && !already_captured?(error)
              capture_exception(error)
            end
            transport&.flush(EXIT_LIMIT_S)
          rescue StandardError
            nil
          end
        end
      end

      def normalize_request(request)
        return nil unless request.is_a?(Hash)

        request.each_with_object({}) do |(key, value), out|
          out[key.to_s] = value.is_a?(Hash) ? value.each_with_object({}) { |(k, v), h| h[k.to_s] = v } : value
        end
      end

      def bounded_map(value, limit)
        out = {}
        return out unless value.is_a?(Hash)

        value.each do |name, entry|
          break if out.length >= limit

          name = name.to_s
          next if name.empty? || !entry.is_a?(String)

          out[clip(name, MAX_CONTEXT_KEY_LENGTH)] = clip(entry, MAX_STRING_LENGTH)
        end
        out
      end

      def clip(value, limit)
        value.length > limit ? value[0, limit] : value
      end

      def now_f
        transport = @state&.transport
        transport ? transport.instance_variable_get(:@now).call : Time.now.to_f
      end

      def iso_time(seconds)
        Time.at(seconds).utc.strftime("%Y-%m-%dT%H:%M:%S") + ".000Z"
      end

      def safe_log(log, message)
        (log || ->(m) { warn(m) }).call(message)
      rescue StandardError
        nil
      end
    end
  end
end

require "realuptime/errors/exit_bang"
require "realuptime/errors/transport"
require "realuptime/errors/rack"
