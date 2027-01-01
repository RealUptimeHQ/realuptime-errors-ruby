# frozen_string_literal: true

module Realuptime
  module Errors
    # exit! runs no at_exit hook. Resque ends each job's process with it, and
    # Unicorn a worker, so the last reports go out before it.
    module ExitBang
      def self.install
        Process.singleton_class.prepend(ForProcess)
        Object.include(ForObject)
      end

      def self.send_last_reports
        Realuptime::Errors.transport&.finish_abruptly(EXIT_LIMIT_S)
      rescue StandardError
        nil
      end

      module ForProcess
        def exit!(*)
          ExitBang.send_last_reports
          super
        end

        # Goes on in a child, and the parent ends without its hooks.
        def daemon(*)
          ExitBang.send_last_reports
          super
        end
      end

      module ForObject
        private

        def exit!(*)
          ExitBang.send_last_reports
          super
        end
      end
    end
    private_constant :ExitBang
  end
end
