# frozen_string_literal: true

module Realuptime
  module Errors
    # Plain Rack middleware: captures an exception escaping the app below it
    # with the default minimal request context (method, path; the status is
    # unknown mid-flight and omitted rather than guessed), then RE-RAISES.
    # The middleware reports; the server keeps deciding what a 500 looks
    # like. Never headers, never cookies, never bodies: the request capture
    # is the same minimal default the JS and Python SDKs use.
    #
    #   use Realuptime::Errors::RackMiddleware
    #
    # Also reports an exception a downstream framework swallowed into
    # env["rack.exception"] / env["action_dispatch.exception"] (Rails's
    # ShowExceptions sets the latter when it renders its own error page) /
    # env["sinatra.error"], so a 500 that never propagates still gets
    # captured. The same exception object is reported once, not twice.
    #
    # Every request gets its own user, tags, context and breadcrumbs, until
    # its response is read.
    #
    # Zero-dependency: this file never requires "rack"; a Rack app is any
    # object answering call(env).
    class RackMiddleware
      def initialize(app)
        @app = app
      end

      def call(env)
        nested = env[SCOPE_ENV_KEY]&.shared
        Realuptime::Errors.isolate(env: env) do
          response = call_and_report(env)
          nested ? response : keep_scope(response, env[SCOPE_ENV_KEY])
        end
      end

      # Method + path from a Rack env, nothing else. Shared with the Rails
      # and Sidekiq integrations so every entry point captures identically.
      def self.request_context(env)
        return nil unless env.is_a?(Hash)

        request = {}
        method = env["REQUEST_METHOD"]
        request["method"] = method.to_s if method
        path = env["PATH_INFO"]
        path = "#{env["SCRIPT_NAME"]}#{path}" if env["SCRIPT_NAME"] && !env["SCRIPT_NAME"].to_s.empty?
        request["path"] = path.to_s if path
        request.empty? ? nil : request
      rescue StandardError
        nil
      end

      # A response body that is produced while the server reads it. The
      # request's scope is current during every call and ends with close.
      class ScopedBody
        def initialize(body, scope)
          @body = body
          @scope = scope
        end

        def close
          @scope.activate { @body.close if @body.respond_to?(:close) }
        ensure
          @scope.shared = false
        end

        def respond_to_missing?(name, include_all = false)
          @body.respond_to?(name, include_all)
        end

        def method_missing(name, *args, &block)
          return super unless @body.respond_to?(name)

          @scope.activate { @body.public_send(name, *args, &block) }
        end
      end
      private_constant :ScopedBody

      private

      def keep_scope(response, scope)
        return response unless scope && response.is_a?(Array) && response.length == 3
        return response if response[2].respond_to?(:to_ary)

        scope.streaming = true
        [response[0], response[1], ScopedBody.new(response[2], scope)]
      end

      def call_and_report(env)
        response = @app.call(env)
        swallowed = swallowed_exception(env) || sinatra_error(env, response)
        report(swallowed, env) if swallowed.is_a?(Exception)
        response
      rescue Exception => e # rubocop:disable Lint/RescueException
        report(e, env)
        raise
      end

      def swallowed_exception(env)
        env["action_dispatch.exception"] || env["rack.exception"]
      end

      # Sinatra also leaves its 404 there, and what the app answers itself.
      def sinatra_error(env, response)
        env["sinatra.error"] if response.is_a?(Array) && response[0].to_i >= 500
      end

      def report(exc, env)
        return if Realuptime::Errors.asked_to_stop?(exc) || already_reported?(exc)

        Realuptime::Errors.capture_exception(exc, request: RackMiddleware.request_context(env))
      rescue StandardError
        nil
      end

      def already_reported?(exc)
        return true if exc.instance_variable_get(:@__realuptime_reported)

        exc.instance_variable_set(:@__realuptime_reported, true)
        false
      rescue StandardError
        false
      end
    end
  end
end
