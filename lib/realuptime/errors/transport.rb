# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "time"

module Realuptime
  module Errors
    # Batched, buffered, backed-off delivery. Mirrors errors-js/
    # client.ts and the Python SDK's _Transport: over_quota pauses until the
    # reset instant, key_revoked disables for the process lifetime,
    # transient failures back off exponentially (5s doubling to 300s), and
    # client-side drops ride the next successful batch as droppedClient so
    # they reach the product's visible drop counters. Nothing here ever
    # raises out to the host app.
    #
    # Delivery runs on ONE background thread per process, woken by enqueue
    # and by the backoff timer. Forking servers (Puma clustered, Unicorn,
    # Sidekiq under a preforking supervisor) are handled by re-spawning the
    # worker when the pid changes: a thread does not survive fork. The events
    # in the buffer at that moment stay the parent's, or each process would
    # send them. `flush` waits for that thread, but never past its limit. One
    # thread sends at a time, one batch per turn, so no event is sent twice
    # side by side. A caller sends or waits only until the events that were
    # there when it called are gone or delivery backs off, so events that
    # other threads add meanwhile never hold it.
    #
    # A batch that is too large (413, or over MAX_BATCH_BYTES before it is
    # sent) is halved until it fits. An event that is too large on its own is
    # dropped and counted, so the events behind it still arrive.
    class Transport
      attr_reader :endpoint

      def initialize(endpoint, opener: nil, now: nil, log: nil, background: true)
        @endpoint = endpoint
        @opener = opener || method(:http_post)
        @now = now || -> { Time.now.to_f }
        @log_fn = log || ->(message) { warn(message) }
        @background = background
        @lock = Mutex.new
        @wake = ConditionVariable.new
        @turn = ConditionVariable.new
        @sender = nil
        @pid = Process.pid
        @enqueued = 0
        @nested_target = 0
        @events = []
        @dropped_since_report = 0
        @in_flight = 0
        @evicted_in_flight = 0
        @batch_size = MAX_EVENTS_PER_BATCH
        @backoff_s = 0.0
        @next_attempt_at = 0.0
        @paused_until = 0.0
        @disabled = false
        @logged_kinds = {}
        @worker = nil
        @closing = false
        # AWS Lambda freezes the process as soon as the handler returns.
        @hold = background && ENV.key?("AWS_LAMBDA_FUNCTION_NAME")
        @unanswered = false
      end

      # Test and diagnostics seams.
      def buffered_count
        @lock.synchronize { @events.length }
      end

      def dropped_pending
        @lock.synchronize { @dropped_since_report }
      end

      def disabled?
        @lock.synchronize { @disabled }
      end

      def enqueue(event)
        target = nil
        notice_fork
        @lock.synchronize do
          return if @disabled

          if @events.length >= BUFFER_MAX
            @events.shift
            if @evicted_in_flight < @in_flight
              @evicted_in_flight += 1
            else
              @dropped_since_report += 1
            end
          end
          @events << event
          target = (@enqueued += 1)
        end
        if @background
          ensure_worker
          @lock.synchronize { @wake.signal }
          @unanswered = !flush(EXIT_LIMIT_S) if @hold && !@unanswered
        else
          send_until(target)
        end
      end

      # Sends what is due, for at most `limit_s`. Without a background thread
      # and without a limit, the calling thread sends. False when the limit
      # came first. Never raises.
      def flush(limit_s = nil)
        notice_fork
        return send_until(@enqueued) if Thread.current == @worker || !(@background || limit_s)

        unless @background
          Thread.new { send_until(@enqueued) }.join(limit_s)
          return
        end
        ensure_worker unless @lock.synchronize { @events.empty? }
        deadline = monotonic + (limit_s || SEND_TIMEOUT_S)
        @lock.synchronize do
          target = @enqueued
          @wake.signal
          while pending?(target) && (left = deadline - monotonic).positive?
            @turn.wait(@lock, left)
          end
          !pending?(target)
        end
      rescue StandardError => e
        log_once("internal", "delivery failed internally: #{e.class}: #{e.message}")
      end

      # flush for exit!, which a signal handler may call, where Ruby allows no
      # lock.
      def finish_abruptly(limit_s)
        worker = @worker
        return if @pid != Process.pid || worker.nil? || worker == Thread.current

        deadline = monotonic + limit_s
        sleep(0.005) while worker.alive? && (@sender || due?) && monotonic < deadline
      end

      # Stops the worker thread (test seam / at_exit).
      def close
        @lock.synchronize do
          @closing = true
          @wake.broadcast
        end
        worker = @worker
        worker&.join(1) if worker && worker != Thread.current
        @worker = nil
      end

      private

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # Returns once the first `target` events ever enqueued are gone, or
      # nothing is due.
      def send_until(target)
        return if nested?(target)

        going = true
        while going
          begin
            return unless take_turn(target)

            going = send_batch
          ensure
            target = [target, end_turn].max
          end
        end
      rescue StandardError => e
        log_once("internal", "delivery failed internally: #{e.class}: #{e.message}")
      end

      # Called from the log callback inside this thread's own turn, which
      # sends the event after this batch.
      def nested?(target)
        @lock.synchronize do
          return false unless @sender == Thread.current

          @nested_target = target
          true
        end
      end

      def take_turn(target)
        @lock.synchronize do
          @turn.wait(@lock) while @sender && pending?(target)
          return false unless pending?(target)

          @sender = Thread.current
          true
        end
      end

      def end_turn
        @lock.synchronize do
          return 0 unless @sender == Thread.current

          settle
          nested = @nested_target
          @nested_target = 0
          @sender = nil
          @unanswered = false
          @turn.broadcast
          nested
        end
      end

      def pending?(target)
        @enqueued - @events.length < target && due?
      end

      def due?
        now = @now.call
        !@disabled && !@events.empty? && now >= @next_attempt_at && now >= @paused_until
      end

      def http_post(url, body)
        uri = URI.parse(url)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = SEND_TIMEOUT_S
        http.read_timeout = SEND_TIMEOUT_S
        req = Net::HTTP::Post.new(uri.request_uri, "content-type" => "application/json")
        req.body = body
        res = http.request(req)
        [res.code.to_i, res.body]
      end

      # No other thread exists in a forked child, and what the parent has not
      # sent yet stays the parent's.
      def notice_fork
        return if @pid == Process.pid

        @pid = Process.pid
        @lock = Mutex.new
        @wake = ConditionVariable.new
        @turn = ConditionVariable.new
        @sender = @worker = nil
        @events = []
        @dropped_since_report = @in_flight = @evicted_in_flight = 0
      end

      def ensure_worker
        @lock.synchronize do
          return if @worker&.alive?

          @closing = false
          @worker = Thread.new { worker_loop }
          @worker.name = "realuptime-errors" if @worker.respond_to?(:name=)
        end
      end

      def worker_loop
        loop do
          wait_s = nil
          @lock.synchronize do
            return if @closing

            if @events.empty?
              @wake.wait(@lock)
            else
              now = @now.call
              due = [@next_attempt_at, @paused_until].max
              wait_s = due - now if due > now
              @wake.wait(@lock, wait_s) if wait_s
            end
          end
          send_until(@enqueued)
        end
      rescue StandardError
        nil
      end

      def log_once(kind, message)
        return if @logged_kinds[kind]

        @logged_kinds[kind] = true
        begin
          @log_fn.call("[realuptime-errors] #{message}")
        rescue StandardError
          nil
        end
      end

      # Counts what was evicted from a batch that did not arrive. Call with
      # @lock held.
      def settle
        @dropped_since_report += @evicted_in_flight
        @in_flight = 0
        @evicted_in_flight = 0
      end

      # Removes the sent events. Call with @lock held.
      def commit(count)
        @events.shift([count - @evicted_in_flight, 0].max)
        @in_flight = 0
        @evicted_in_flight = 0
      end

      def shrink_or_drop(count, dropped_client)
        @lock.synchronize do
          @dropped_since_report += dropped_client
          if count > 1
            @batch_size = count / 2
            return
          end
          commit(count)
          @dropped_since_report += 1
        end
        log_once(
          "oversize",
          "an event is too large for the ingest endpoint and was dropped; the events after it are still sent."
        )
      end

      # Sends one batch. False when the answer says to stop for now.
      def send_batch
        events = nil
        dropped_client = 0
        @lock.synchronize do
          settle
          return false unless due?

          events = @events[0, @batch_size]
          @in_flight = events.length
          dropped_client = @dropped_since_report
          @dropped_since_report = 0
        end
        batch = { "sdk" => "#{SDK_NAME}/#{SDK_VERSION}", "droppedClient" => dropped_client, "events" => events }
        begin
          payload = JSON.generate(batch)
          if payload.bytesize > MAX_BATCH_BYTES
            shrink_or_drop(events.length, dropped_client)
            return true
          end
          status, raw = @opener.call(@endpoint, payload)
        rescue StandardError
          @lock.synchronize { @dropped_since_report += dropped_client }
          back_off("network", "cannot reach the ingest endpoint; buffering and retrying")
          return false
        end
        body = begin
          raw && !raw.empty? ? JSON.parse(raw) : {}
        rescue StandardError
          {}
        end
        body = {} unless body.is_a?(Hash)

        if status >= 200 && status < 300
          @lock.synchronize do
            commit(events.length)
            @batch_size = [@batch_size * 2, MAX_EVENTS_PER_BATCH].min
            @backoff_s = 0.0
            @next_attempt_at = 0.0
          end
          if body["overQuota"]
            pause_until((body["quota"] || {})["resetsAt"])
            log_once("over-quota", OVER_QUOTA_MESSAGE)
            return false
          end
          return true
        end

        reason = body["reason"]
        if status == 403 && reason == "key_revoked"
          @lock.synchronize do
            @disabled = true
            @events.clear
          end
          log_once(
            "revoked",
            "this project's ingest key was revoked; error reporting is disabled for this process. " \
            "Rotate the key in realuptime Errors settings and redeploy with the new DSN."
          )
          return false
        end
        if status == 429 && reason == "over_quota"
          @lock.synchronize { commit(events.length) }
          pause_until(body["resetsAt"])
          log_once("over-quota", OVER_QUOTA_MESSAGE)
          return false
        end
        if status == 400
          @lock.synchronize do
            commit(events.length)
            @dropped_since_report += dropped_client
          end
          log_once(
            "malformed",
            "the server refused a batch as malformed: #{body["error"] || "no detail"}. This is an SDK bug worth reporting."
          )
          return true
        end
        if status == 413
          shrink_or_drop(events.length, dropped_client)
          return true
        end

        @lock.synchronize { @dropped_since_report += dropped_client }
        back_off("transient", "ingest endpoint answered #{status}; buffering and retrying")
        false
      end

      OVER_QUOTA_MESSAGE = "monthly event quota reached; pausing until the window resets. " \
                           "Dropped events are counted and shown on your realuptime Errors dashboard."

      def pause_until(resets_at)
        parsed = nil
        if resets_at.is_a?(String)
          begin
            parsed = Time.iso8601(resets_at).to_f
          rescue StandardError
            parsed = nil
          end
        end
        @lock.synchronize { @paused_until = parsed || (@now.call + 3600.0) }
      end

      def back_off(kind, message)
        @lock.synchronize do
          @backoff_s = @backoff_s <= 0 ? BACKOFF_START_S : [@backoff_s * 2, BACKOFF_MAX_S].min
          @next_attempt_at = @now.call + @backoff_s
        end
        log_once(kind, "#{message} (backing off).")
      end
    end
  end
end
