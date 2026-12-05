# frozen_string_literal: true

module Aikido::Zen
  class Sidequest::Deadline
    def initialize(timeout_ms)
      @ends_at = now + timeout_ms / 1000.0
    end

    def passed?
      remaining <= 0
    end

    # In seconds, like Net::HTTP timeouts
    def remaining
      [@ends_at - now, 0].max
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
