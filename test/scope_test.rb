# frozen_string_literal: true

require_relative "test_helper"
require "realuptime/errors/rails"
require "realuptime/errors/sidekiq"

class ScopeTest < Minitest::Test
  include SdkTestSupport

  SDK = Realuptime::Errors

  def event(message)
    @server.events.find { |e| e["message"] == message }
  end

  def user_id(message)
    event(message)["user"]&.fetch("id")
  end

  def env(path)
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path }
  end

  def in_turn(names, runner)
    ready = Queue.new
    go = Queue.new
    workers = names.map { |name| runner.call { yield name, -> { ready << 1; go.pop } } }
    names.each { ready.pop }
    names.each { go << 1 }
    workers.each(&:value)
  end

  def test_threads_at_the_same_time_keep_their_own_scope
    setup_sdk
    in_turn(%w[alice bob], Thread.method(:new)) do |name, pause|
      SDK.set_user(id: name)
      SDK.set_tag("tenant", name)
      SDK.set_context("cart", name)
      SDK.add_breadcrumb("step #{name}")
      pause.call
      SDK.capture_exception(ArgumentError.new(name))
    end
    %w[alice bob].each do |name|
      assert_equal({ "id" => name }, event(name)["user"])
      assert_equal({ "tenant" => name }, event(name)["tags"])
      assert_equal({ "cart" => name }, event(name)["context"])
      assert_equal(["step #{name}"], event(name)["breadcrumbs"].map { |c| c["message"] })
    end
  end

  def test_fibers_keep_their_own_scope
    setup_sdk
    fibers = %w[alice bob].map do |name|
      Fiber.new do
        SDK.set_user(id: name)
        Fiber.yield
        SDK.capture_message(name)
      end
    end
    2.times { fibers.each(&:resume) }
    assert_equal %w[alice bob], [user_id("alice"), user_id("bob")]
  end

  def test_tags_and_context_set_at_startup_reach_every_thread
    setup_sdk
    SDK.set_tag("service", "billing")
    SDK.set_tag("gone", "x")
    SDK.set_tag("gone", nil)
    SDK.set_context("region", "eu")
    SDK.set_user(id: "main")
    Thread.new do
      SDK.set_tag("tenant", "acme")
      SDK.capture_message("worker")
    end.join
    SDK.capture_message("main")
    assert_equal({ "service" => "billing", "tenant" => "acme" }, event("worker")["tags"])
    assert_equal({ "region" => "eu" }, event("worker")["context"])
    refute event("worker").key?("user")
    assert_equal({ "service" => "billing" }, event("main")["tags"])
    assert_equal "main", user_id("main")
  end

  def test_a_second_init_starts_clean
    setup_sdk
    SDK.set_user(id: "alice")
    SDK.set_tag("a", "b")
    setup_sdk
    SDK.capture_message("after")
    refute event("after").key?("user")
    refute event("after").key?("tags")
  end

  def request_app
    lambda do |env|
      if env["PATH_INFO"] == "/first"
        SDK.set_user(id: "alice")
        SDK.set_tag("tenant", "acme")
        SDK.add_breadcrumb("signed in")
      end
      raise ArgumentError, env["PATH_INFO"]
    end
  end

  def test_a_request_starts_clean_on_a_reused_thread
    [SDK::RackMiddleware, SDK::Rails::RailsMiddleware].each do |middleware|
      app = middleware.new(request_app)
      both = lambda do
        SDK.set_user(id: "stale")
        %w[/first /second].each { |path| assert_raises(ArgumentError) { app.call(env(path)) } }
      end
      [both, -> { Thread.new(&both).join }].each do |run|
        setup_sdk
        run.call
        assert_equal "alice", user_id("/first")
        assert_equal "acme", event("/first")["tags"]["tenant"]
        refute event("/second").key?("user")
        refute event("/second").fetch("tags", {}).key?("tenant")
        assert_nil event("/second")["breadcrumbs"]
      end
    end
  end

  def test_two_middlewares_on_one_request_share_its_scope
    setup_sdk
    inner = SDK::RackMiddleware.new(request_app)
    outer = SDK::RackMiddleware.new(lambda do |e|
      begin
        inner.call(e)
      rescue ArgumentError
        raise "outer"
      end
    end)
    assert_raises(RuntimeError) { outer.call(env("/first")) }
    assert_equal %w[alice alice], [user_id("/first"), user_id("outer")]
  end

  class Body
    def initialize(name)
      @name = name
    end

    def each
      SDK.capture_message("#{@name} starts")
      SDK.set_tag("tenant", @name)
      yield "x"
      SDK.capture_message("#{@name} ends")
    end

    def to_path
      "/tmp/#{@name}"
    end

    def close
      SDK.capture_message("#{@name} closes")
    end
  end

  def test_a_streamed_response_keeps_the_scope_of_its_request
    setup_sdk
    app = SDK::RackMiddleware.new(lambda do |env|
      SDK.set_user(id: env["PATH_INFO"])
      [200, {}, Body.new(env["PATH_INFO"])].freeze
    end)
    alice, bob = %w[alice bob].map { |name| app.call(env(name)).fetch(2) }
    alice.each { |_| bob.each { |_| nil } }
    [alice, bob].each(&:close)
    SDK.capture_message("after")
    %w[alice bob].each do |name|
      assert_equal [name] * 3, (%w[starts ends closes].map { |step| user_id("#{name} #{step}") })
      assert_equal({ "tenant" => name }, event("#{name} ends")["tags"])
    end
    refute event("after").key?("user")
    refute event("after").key?("tags")
    assert_equal "/tmp/alice", alice.to_path
    refute alice.respond_to?(:to_ary)
    assert_raises(NoMethodError) { alice.to_ary }
  end

  def test_a_streaming_body_that_takes_the_stream_keeps_the_scope
    setup_sdk
    app = SDK::RackMiddleware.new(lambda do |_env|
      SDK.set_user(id: "alice")
      [200, {}, ->(stream) { stream << "x" && SDK.capture_message("called") }]
    end)
    written = []
    app.call(env("/")).fetch(2).call(written)
    assert_equal [["x"], "alice"], [written, user_id("called")]
  end

  def test_an_inner_middleware_in_a_new_fiber_joins_the_request
    setup_sdk
    inner = SDK::RackMiddleware.new(->(_env) { raise ArgumentError, "inner" })
    app = SDK::RackMiddleware.new(lambda do |e|
      SDK.set_user(id: "alice")
      Fiber.new do
        assert_raises(ArgumentError) { inner.call(e) }
        SDK.capture_message("fiber")
      end.resume
      [200, {}, []]
    end)
    app.call(env("/"))
    assert_equal "alice", user_id("inner")
    refute event("fiber").key?("user")
  end

  def test_tags_set_in_a_fiber_of_the_main_thread_stay_there
    setup_sdk
    Fiber.new { SDK.set_tag("tenant", "acme") }.resume
    Enumerator.new { |y| y << SDK.set_tag("tenant", "acme") }.next
    SDK.capture_message("root")
    refute event("root").key?("tags")
    SDK.set_tag("service", "billing")
    Thread.new { SDK.capture_message("thread") }.join
    assert_equal({ "service" => "billing" }, event("thread")["tags"])
  end

  def test_an_inline_sidekiq_job_starts_with_the_request_and_gives_the_scope_back
    setup_sdk
    jobs = SDK::Sidekiq::ServerMiddleware.new
    app = SDK::RackMiddleware.new(lambda do |_env|
      SDK.set_user(id: "alice")
      jobs.call(Object.new, {}, "default") do
        SDK.capture_message("outer job")
        SDK.set_user(id: "bob")
        jobs.call(Object.new, {}, "default") { SDK.set_user(id: "carol") }
        SDK.capture_message("outer job again")
      end
      SDK.capture_message("request")
      [200, {}, []]
    end)
    app.call(env("/"))
    assert_equal %w[alice bob alice], [user_id("outer job"), user_id("outer job again"), user_id("request")]
  end

  def test_a_job_starts_clean_on_a_reused_thread
    setup_sdk
    middleware = SDK::Sidekiq::ServerMiddleware.new
    job = lambda do |name, user|
      assert_raises(ArgumentError) do
        middleware.call(Object.new, { "wrapped" => "J" }, "default") do
          SDK::Rails.perform_reporting(Object.new) do
            SDK.set_user(id: user) if user
            raise ArgumentError, name
          end
        end
      end
    end
    Thread.new do
      job.call("first", "alice")
      job.call("second", nil)
    end.join
    assert_equal([%w[first alice], %w[first alice], ["second", nil], ["second", nil]],
                 @server.events.map { |e| [e["message"], e["user"]&.fetch("id")] })
  end

  def test_a_job_inside_a_request_gives_the_scope_back
    setup_sdk
    app = SDK::RackMiddleware.new(lambda do |_env|
      SDK.set_user(id: "alice")
      SDK::Rails.perform_reporting(Object.new) do
        SDK.capture_message("inherited")
        SDK.set_user(id: "bob")
        SDK.capture_message("job")
      end
      raise ArgumentError, "request"
    end)
    assert_raises(ArgumentError) { app.call(env("/")) }
    assert_equal %w[alice bob alice], [user_id("inherited"), user_id("job"), user_id("request")]
  end
end
