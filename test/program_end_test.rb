# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "socket"

# One error counts once, also when the program that captured it dies from it.
class ProgramEndTest < Minitest::Test
  PRELUDE = <<~RUBY
    require "realuptime/errors"

    Realuptime::Errors.init(
      dsn: "https://realuptime.test/api/errors/v1/ingest/rue_test",
      opener: lambda do |_url, body|
        JSON.parse(body)["events"].each { |event| puts "\#{event["exceptionType"]}: \#{event["message"].lines.first.chomp}" }
        [200, "{}"]
      end
    )

    class Wrapper < StandardError; end

    def boom
      raise ArgumentError, "boom"
    end

    def notify
      raise IOError, "mail is down"
    end

    def capturing
      boom
    rescue ArgumentError => e
      Realuptime::Errors.capture_exception(e)
      yield e
    end
  RUBY

  def run_program(body, status: 1)
    stdout, stderr, ended = Open3.capture3(
      RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", PRELUDE + body
    )
    status.nil? ? assert_nil(ended.exitstatus, stderr) : assert_equal(status, ended.exitstatus, stderr)
    refute_includes stderr, "realuptime-errors]"
    stdout.lines.map(&:chomp)
  end

  SLOW = <<~RUBY
    $stdout.sync = true
    Realuptime::Errors.init(
      dsn: "https://realuptime.test/api/errors/v1/ingest/rue_test",
      opener: lambda do |_url, body|
        sleep 0.3
        JSON.parse(body)["events"].each { |event| puts event["message"] }
        [200, "{}"]
      end
    )
    def message(text)
      Realuptime::Errors.capture_message(text)
    end
  RUBY

  def test_reports_of_a_process_that_ends_with_exit_bang_arrive
    skip "needs fork" unless Process.respond_to?(:fork)
    ["exit!", "exit!(false)", "Process.exit!(3)", "Process.exit!", "trap(:TERM) { exit!(0) }; Process.kill(:TERM, $$); sleep 5"].each do |ending|
      program = "2.times { |i| fork { message(\"job \#{i}\"); #{ending} } }; Process.waitall"
      assert_equal ["job 0", "job 1"], run_program(SLOW + program, status: 0).sort, ending
    end
  end

  def test_exit_bang_keeps_its_status_and_waits_no_longer_than_the_limit
    silent = TCPServer.new("127.0.0.1", 0)
    dsn = "http://127.0.0.1:#{silent.addr[1]}/api/errors/v1/ingest/rue_test"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    run_program("Realuptime::Errors.init(dsn: #{dsn.inspect}); Realuptime::Errors.capture_message(\"x\"); exit!(4)", status: 4)
    assert_in_delta 3.0, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, 1.5
  ensure
    silent&.close
  end

  def test_a_report_the_parent_has_not_sent_yet_is_not_sent_by_its_children
    skip "needs fork" unless Process.respond_to?(:fork)
    program = "message(\"parent\"); 2.times { |i| fork { message(\"child \#{i}\") if i == 0 } }; Process.waitall"
    assert_equal ["child 0", "parent"], run_program(SLOW + program, status: 0).sort
  end

  def test_in_aws_lambda_a_report_arrives_before_the_handler_returns
    program = "ENV[\"AWS_LAMBDA_FUNCTION_NAME\"] = \"f\"\n#{SLOW}message(\"lambda\"); puts \"returned\""
    assert_equal %w[lambda returned], run_program(program, status: 0)
  end

  def test_an_error_nobody_captured_is_reported
    assert_equal ["ArgumentError: boom"], run_program("boom")
  end

  def test_a_captured_error_raised_again_counts_once
    assert_equal ["ArgumentError: boom"], run_program("capturing { raise }")
    assert_equal ["ArgumentError: boom"], run_program("capturing { |e| raise e, \"while importing\" }")
  end

  def test_an_error_that_wraps_a_captured_one_counts_once
    assert_equal ["ArgumentError: boom"], run_program("capturing { raise Wrapper, \"import failed\" }")
    assert_equal ["ArgumentError: boom"], run_program("capturing { |e| raise Wrapper, e.message, e.backtrace }")
    assert_equal ["ArgumentError: boom"],
                 run_program("begin; capturing { raise }; rescue ArgumentError; raise Wrapper, \"import failed\"; end")
  end

  def test_a_different_error_with_the_same_text_is_reported
    assert_equal ["ArgumentError: boom"] * 2, run_program("capturing { nil }; boom")
  end

  def test_a_new_error_in_the_rescue_of_a_captured_one_is_reported
    assert_equal ["ArgumentError: boom", "IOError: mail is down"], run_program("capturing { notify }")
    assert_equal ["ArgumentError: boom", "ZeroDivisionError: divided by 0"], run_program("capturing { 1 / 0 }")
    events = run_program("capturing { nil.missing }")
    assert_equal "ArgumentError: boom", events.first
    assert_match(/\ANoMethodError: undefined method/, events.last)
    assert_equal 2, events.length
  end

  def test_a_failing_fallback_in_the_rescue_is_reported
    fetch = "def fetch(name); raise IOError, name; end\n"
    rescued = "rescue IOError => e; Realuptime::Errors.capture_exception(e)"
    {
      "a fallback" => "def load\n  fetch(\"one\")\n#{rescued}\n  fetch(\"two\")\nend\nload",
      "a fallback after other lines" => "def load\n  1\n  fetch(\"one\")\n#{rescued}\n  fetch(\"two\")\nend\nload",
      "a fallback in a block" => "def load\n  fetch(\"one\")\n#{rescued}\n  1.times { fetch(\"two\") }\nend\nload",
      "a fallback that raises its error with a new text" =>
        "def get(name)\n  fetch(\"no\")\nrescue IOError => e\n  raise e, name\nend\n" \
        "def load\n  get(\"one\")\n#{rescued}\n  get(\"two\")\nend\nload",
      "a fallback on one line" => "def load; fetch(\"one\"); #{rescued}; fetch(\"two\"); end; load",
      "a fallback in an ensure" => "def load\n  fetch(\"one\")\n#{rescued}\n  raise\nensure\n  fetch(\"two\")\nend\nload",
      "a method made from a block" => "define_singleton_method(:get) { |n| raise IOError, n }\n" \
                                      "define_singleton_method(:load) do\n  begin\n    get(\"one\")\n  #{rescued}\n" \
                                      "    get(\"two\")\n  end\nend\nload",
      "a method that calls itself" => "def load(last)\n  raise IOError, \"two\" if last\n  begin\n    fetch(\"one\")\n" \
                                      "  #{rescued}\n    load(true)\n  end\nend\nload(false)"
    }.each do |name, code|
      assert_equal ["IOError: one", "IOError: two"], run_program(fetch + code), name
    end
  end

  def test_a_failure_in_another_method_of_the_same_name_is_reported
    ["raise IOError, \"mail is down\"", "1.times { raise IOError, \"mail is down\" }"].each do |failure|
      events = run_program(<<~RUBY)
        class Notify
          def call
            #{failure}
          end
        end
        class Import
          def call
            boom
          rescue ArgumentError => e
            Realuptime::Errors.capture_exception(e)
            Notify.new.call
          end
        end
        Import.new.call
      RUBY
      assert_equal ["ArgumentError: boom", "IOError: mail is down"], events, failure
    end
  end

  def test_a_wrong_call_of_the_method_that_failed_is_reported
    events = run_program("capturing { boom(1) }")
    assert_equal 2, events.length, events.inspect
    assert_match(/\AArgumentError: wrong number of arguments/, events.last)
  end

  def test_a_wrapper_counts_once_wherever_the_rescue_stands
    rescued = "rescue ArgumentError => e\n Realuptime::Errors.capture_exception(e)\n"
    {
      "a method" => "def work\n  1\n  boom\n#{rescued}  raise Wrapper\nend\nwork",
      "one line" => "def work; boom; #{rescued.tr("\n", ";")} raise Wrapper; end; work",
      "a block in the rescue" => "def work\n  boom\n#{rescued}  1.times { raise Wrapper }\nend\nwork",
      "a block" => "1.times do\n  begin\n    boom\n  #{rescued}    raise Wrapper\n  end\nend",
      "a thread" => "Thread.report_on_exception = false\n" \
                    "Thread.new do\n  begin\n    boom\n  #{rescued}    raise Wrapper\n  end\nend.join",
      "a method made from a block" => "define_singleton_method(:work) do\n  begin\n    boom\n  #{rescued}" \
                                      "    raise Wrapper\n  end\nend\nwork",
      "an ensure" => "def work\n  boom\n#{rescued}  raise\nensure\n  raise Wrapper\nend\nwork",
      "an outer rescue" => "def work\n  capturing { raise }\nrescue ArgumentError\n  raise Wrapper\nend\nwork",
      "two wrappers" => "def work\n  capturing { raise IOError }\nrescue IOError\n  raise Wrapper\nend\nwork"
    }.each do |name, code|
      assert_equal ["ArgumentError: boom"], run_program(code), name
    end
  end

  def test_an_error_ruby_itself_raises_in_the_rescue_is_reported
    {
      "FrozenError" => "@seen = 1",
      "LocalJumpError" => "yield",
      "TypeError" => "odd = Object.new; def odd.to_a; 1; end; [*odd]",
      "NameError" => "missing_name"
    }.each do |name, code|
      events = run_program(<<~RUBY)
        def self.work
          boom
        rescue ArgumentError => e
          Realuptime::Errors.capture_exception(e)
          #{code}
        end
        #{"freeze" if name == "FrozenError"}
        work
      RUBY
      assert_equal ["ArgumentError: boom", name], [events.first, events.last[/\A\w+/]], events.inspect
      assert_equal 2, events.length, name
    end
  end

  def test_a_frozen_error_is_reported_without_a_complaint
    assert_includes run_program("capturing { |e| e.freeze; Realuptime::Errors.capture_exception(e); raise Wrapper }"),
                    "ArgumentError: boom"
  end

  def test_a_program_that_is_asked_to_stop_has_no_error
    %w[TERM INT HUP].each do |signal|
      assert_empty run_program("Process.kill(:#{signal}, Process.pid); sleep", status: nil), signal
    end
    assert_empty run_program("exit 3", status: 3)
  end

  def test_the_end_of_a_program_waits_three_seconds_for_a_silent_service
    silent = TCPServer.new("127.0.0.1", 0)
    program = <<~RUBY
      require "realuptime/errors"
      Realuptime::Errors.init(dsn: "http://127.0.0.1:#{silent.addr[1]}/api/errors/v1/ingest/rue_test")
      Realuptime::Errors.capture_message("one")
      raise "boom"
    RUBY
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Open3.capture3({ "no_proxy" => "127.0.0.1" }, RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", program)
    assert_in_delta 3.7, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, 0.9
  ensure
    silent&.close
  end

  def test_the_last_report_is_sent_also_without_reports_of_unhandled_errors
    assert_equal [": one"], run_program(<<~RUBY, status: 0)
      Realuptime::Errors.init(dsn: Realuptime::Errors.transport.endpoint, capture_unhandled: false,
                              opener: Realuptime::Errors.transport.instance_variable_get(:@opener))
      Realuptime::Errors.capture_message("one")
    RUBY
  end
end
