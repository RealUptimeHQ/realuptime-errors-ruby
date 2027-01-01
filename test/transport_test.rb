# frozen_string_literal: true

require_relative "test_helper"

class TransportTest < Minitest::Test
  include SdkTestSupport

  def capture(n)
    n.times { |i| Realuptime::Errors.capture_message("m#{i}") }
  end

  def test_buffer_is_bounded_and_drops_are_counted_then_reported
    setup_sdk
    @server.fail_with(Errno::ECONNREFUSED)
    capture(1) # first attempt fails -> backoff
    assert_equal 1, @server.calls.length
    capture(250) # buffered while backing off: 251 > 200, 51 evicted
    transport = Realuptime::Errors.transport
    assert_equal 200, transport.buffered_count
    assert_equal 51, transport.dropped_pending
    assert_equal 1, @server.calls.length, "no sends during backoff"

    @server.responses.clear
    @server.respond(200, {})
    @clock.advance(6)
    Realuptime::Errors.flush
    assert_equal 51, @server.batches.fetch(1)["droppedClient"]
    assert_equal 50, @server.batches.fetch(1)["events"].length
    # The same flush drains the rest in 50-event batches; later batches carry 0.
    assert_equal 0, transport.buffered_count
    assert_equal 0, @server.batches.last["droppedClient"]
    assert_equal 5, @server.batches.length # the failed attempt plus 200 events / 50 per batch
  end

  def test_exponential_backoff_with_cap_and_reset_on_success
    setup_sdk
    @server.fail_with(RuntimeError.new("down"))
    capture(1)
    attempts = [@server.calls.length]
    [5, 10, 20, 40, 80, 160, 300, 300].each do |expected_wait|
      @clock.advance(expected_wait - 0.5)
      Realuptime::Errors.flush
      assert_equal attempts.last, @server.calls.length, "must not retry before #{expected_wait}s"
      @clock.advance(0.5)
      Realuptime::Errors.flush
      assert_equal attempts.last + 1, @server.calls.length, "retries at #{expected_wait}s"
      attempts << @server.calls.length
    end
    @server.responses.clear
    @server.respond(200, {})
    @clock.advance(300)
    Realuptime::Errors.flush
    assert_equal 0, Realuptime::Errors.transport.buffered_count
    # Backoff reset: a fresh failure starts again at 5s.
    @server.responses.clear
    @server.fail_with(RuntimeError.new("down"))
    capture(1)
    n = @server.calls.length
    @clock.advance(4.9)
    Realuptime::Errors.flush
    assert_equal n, @server.calls.length
    @clock.advance(0.2)
    Realuptime::Errors.flush
    assert_equal n + 1, @server.calls.length
    assert_equal 1, @logs.count { |l| l.include?("cannot reach") }, "logs once"
  end

  def test_over_quota_429_drops_the_batch_and_pauses_until_reset
    setup_sdk
    @server.respond(429, { "reason" => "over_quota", "resetsAt" => "1970-01-12T14:00:00.000Z" })
    capture(1)
    assert_equal 1, @server.calls.length
    assert_equal 0, Realuptime::Errors.transport.buffered_count, "the refused batch is dropped, not retried"
    capture(1)
    assert_equal 1, @server.calls.length, "paused"
    assert_equal 1, Realuptime::Errors.transport.buffered_count, "buffered until the window resets"
    @clock.now = Time.utc(1970, 1, 12, 14, 0, 1).to_f
    Realuptime::Errors.flush
    assert_equal 2, @server.calls.length
    assert_equal 1, (@logs.count { |l| l.include?("quota") })
  end

  def test_over_quota_flag_on_a_2xx_pauses_too
    setup_sdk
    @server.respond(200, { "overQuota" => true, "quota" => { "resetsAt" => "not a date" } })
    capture(1)
    capture(1)
    assert_equal 1, @server.calls.length
    @clock.advance(3601)
    Realuptime::Errors.flush
    assert_equal 2, @server.calls.length
  end

  def test_revoked_key_disables_for_the_process
    setup_sdk
    @server.respond(403, { "reason" => "key_revoked" })
    capture(1)
    capture(5)
    assert_equal 1, @server.calls.length
    assert Realuptime::Errors.transport.disabled?
    assert_equal 0, Realuptime::Errors.transport.buffered_count
    assert_equal 1, (@logs.count { |l| l.include?("revoked") })
  end

  def test_malformed_400_drops_the_batch_keeps_the_drop_count_and_continues
    setup_sdk
    @server.fail_with(RuntimeError.new("down")) # 1st call fails, then 400, then 200
    capture(1)
    capture(202) # evicts 3
    @server.responses.clear
    @server.respond(400, { "error" => "bad" }).respond(200, {})
    @clock.advance(6)
    Realuptime::Errors.flush
    # The 400 batch carried droppedClient=3 but was refused; the count was
    # given back and rides the next (accepted) batch.
    assert_equal 3, @server.batches.fetch(1)["droppedClient"]
    assert_equal 3, @server.batches.fetch(2)["droppedClient"]
    assert_equal 0, @server.batches.fetch(3)["droppedClient"]
    assert_equal 0, Realuptime::Errors.transport.buffered_count
    assert_equal 1, (@logs.count { |l| l.include?("malformed") })
  end

  def test_other_5xx_backs_off_without_dropping
    setup_sdk
    @server.respond(503, "not json")
    capture(1)
    assert_equal 1, Realuptime::Errors.transport.buffered_count
    @server.responses.clear
    @server.respond(200, {})
    Realuptime::Errors.flush
    assert_equal 1, @server.calls.length, "still backing off"
    @clock.advance(5)
    Realuptime::Errors.flush
    assert_equal 2, @server.calls.length
    assert_equal 0, Realuptime::Errors.transport.buffered_count
  end

  def test_background_thread_delivers_without_a_flush
    setup_sdk(background: true, now: nil)
    delivered = Queue.new
    server = @server
    Realuptime::Errors.close
    Realuptime::Errors.init(dsn: "https://realuptime.test/x", background: true, capture_unhandled: false,
                            send_device_info: false, log: ->(m) { @logs << m },
                            opener: lambda { |url, body|
                              result = server.to_proc.call(url, body)
                              delivered << true
                              result
                            })
    Realuptime::Errors.capture_message("async")
    assert_equal true, delivered.pop # blocks until the worker thread sends (minitest's own timeout guards a hang)
    assert_equal "async", @server.events.fetch(0)["message"]
    deadline = Time.now + 2
    sleep 0.01 while Realuptime::Errors.transport.buffered_count.positive? && Time.now < deadline
    assert_equal 0, Realuptime::Errors.transport.buffered_count
    Realuptime::Errors.close
  end

  def test_opener_returning_non_json_body_is_tolerated
    setup_sdk
    @server.respond(200, "")
    capture(1)
    assert_equal 0, Realuptime::Errors.transport.buffered_count
  end

  # An intake that refuses any batch holding an event named "big".
  def sized_intake(delay: 0)
    intake = { status: nil, calls: 0, batches: [] }
    intake[:opener] = lambda do |_url, body|
      intake[:calls] += 1
      sleep(delay) if delay.positive?
      next [intake[:status], "{}"] if intake[:status]

      batch = JSON.parse(body)
      next [413, '{"reason":"oversize_body"}'] if batch["events"].any? { |e| e["message"] == "big" }

      intake[:batches] << batch
      [200, "{}"]
    end
    intake
  end

  def accepted(intake)
    intake[:batches].flat_map { |b| b["events"].map { |e| e["message"] } }
  end

  def test_only_the_event_that_is_too_large_is_dropped
    intake = sized_intake
    setup_sdk(opener: intake[:opener])
    intake[:status] = 503
    names = (0...60).map { |i| i == 17 ? "big" : "e#{i}" }
    names.each { |name| Realuptime::Errors.capture_message(name) }
    intake[:status] = nil
    @clock.advance(6)
    Realuptime::Errors.flush
    assert_equal names - ["big"], accepted(intake)
    assert_equal(1, intake[:batches].sum { |b| b["droppedClient"] })
    assert_equal(1, @logs.count { |l| l.include?("too large") })
    calls = intake[:calls]
    @clock.advance(1000)
    Realuptime::Errors.flush
    assert_equal calls, intake[:calls]
  end

  def test_a_body_over_the_limit_is_never_sent
    intake = sized_intake
    setup_sdk(opener: intake[:opener])
    Realuptime::Errors.transport.enqueue("message" => "x" * Realuptime::Errors::MAX_BATCH_BYTES)
    Realuptime::Errors.capture_message("small")
    assert_equal ["small"], accepted(intake)
    assert_equal 1, intake[:calls]
  end

  def test_the_worker_and_flushing_threads_never_send_an_event_twice_or_lose_one
    intake = sized_intake(delay: 0.005)
    setup_sdk(opener: intake[:opener], background: true)
    threads = Array.new(8) do |w|
      Thread.new do
        10.times do |i|
          Realuptime::Errors.capture_message("w#{w}-#{i}")
          Realuptime::Errors.flush
        end
      end
    end
    threads.each(&:join)
    Realuptime::Errors.flush
    assert_equal (0...8).flat_map { |w| (0...10).map { |i| "w#{w}-#{i}" } }.sort, accepted(intake).sort
  end

  def elapsed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end

  def test_events_of_other_threads_never_hold_a_caller
    [true, false].each do |background|
      intake = sized_intake(delay: 0.02)
      setup_sdk(opener: intake[:opener], background: background)
      stop = false
      threads = Array.new(8) do
        Thread.new do
          slowest = 0
          until stop
            slowest = [slowest, elapsed { Realuptime::Errors.capture_message("e") }].max
            sleep 0.005
          end
          slowest
        end
      end
      sleep 0.1
      flushed = elapsed { Realuptime::Errors.flush }
      sleep 1
      stop = true
      assert_operator threads.map(&:value).max, :<, 0.7
      assert_operator flushed, :<, 0.7
    end
  end

  def test_a_capture_returns_after_its_own_event_was_sent
    intake = sized_intake(delay: 0.2)
    setup_sdk(opener: intake[:opener])
    other = Thread.new { Realuptime::Errors.capture_message("other") }
    sleep 0.05
    Realuptime::Errors.capture_message("main")
    assert_equal %w[other main], accepted(intake)
    other.join
  end

  def test_callers_waiting_on_a_failing_intake_do_not_each_try_in_turn
    intake = sized_intake(delay: 0.2)
    intake[:status] = 503
    setup_sdk(opener: intake[:opener])
    Array.new(8) { Thread.new { Realuptime::Errors.capture_message("e") } }.each(&:join)
    assert_equal 1, intake[:calls]
  end

  def test_an_event_captured_by_the_log_callback_is_sent
    intake = sized_intake
    setup_sdk(opener: intake[:opener], log: ->(_message) { Realuptime::Errors.capture_message("logged") })
    Realuptime::Errors.capture_message("big")
    assert_equal ["logged"], accepted(intake)
  end

  def test_an_overflow_during_a_delivery_loses_no_later_event
    intake = sized_intake
    names = (0...Realuptime::Errors::BUFFER_MAX).map { |i| "e#{i}" }
    opener = lambda do |url, body|
      names.each { |name| Realuptime::Errors.capture_message(name) } if intake[:calls].zero?
      intake[:opener].call(url, body)
    end
    setup_sdk(opener: opener)
    Realuptime::Errors.capture_message("big")
    assert_equal names, accepted(intake)
    assert_equal(1, intake[:batches].sum { |b| b["droppedClient"] })
  end

  def test_an_event_keeps_its_id_when_it_is_sent_again
    setup_sdk
    @server.fail_with(RuntimeError.new("the answer was lost"))
    @server.respond(200, {})
    capture(1)
    @clock.advance(6)
    capture(1)
    first = @server.batches.fetch(0)["events"].fetch(0)["eventId"]
    again, other = @server.batches.fetch(1)["events"].map { |e| e["eventId"] }
    assert_match(/\A[0-9a-f-]{36}\z/, first)
    assert_equal first, again
    refute_equal first, other
  end

  def test_a_silent_service_holds_neither_a_capture_nor_a_flush_past_its_limit
    answer = Queue.new
    sent = Queue.new
    transport = Realuptime::Errors::Transport.new("https://x", opener: lambda { |_url, body|
      answer.pop
      sent << JSON.parse(body)["events"].map { |event| event["message"] }
      [200, "{}"]
    })
    took = lambda do |&block|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      block.call
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end
    assert_operator took.call { transport.enqueue({ "message" => "a" }) }, :<, 0.2
    assert_in_delta 0.3, took.call { transport.flush(0.3) }, 0.2
    answer << true
    assert_operator took.call { transport.flush(5) }, :<, 1
    assert_equal ["a"], sent.pop
    inline = Realuptime::Errors::Transport.new("https://x", background: false, log: ->(_line) {}, opener: lambda { |_url, _body|
      raise IOError unless answer.closed?

      sleep
    })
    inline.enqueue({ "message" => "b" })
    inline.instance_variable_set(:@next_attempt_at, 0.0)
    answer.close
    assert_in_delta 0.3, took.call { inline.flush(0.3) }, 0.2
    assert_equal 0, transport.buffered_count
  ensure
    transport&.close
  end
end
