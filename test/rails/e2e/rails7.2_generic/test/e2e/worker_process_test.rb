# frozen_string_literal: true

require "test_helper"

class WorkerProcessTest < ActiveSupport::TestCase
  # Mirrors config/puma.rb's worker count.
  WORKER_COUNT = Integer(ENV.fetch("WEB_CONCURRENCY", 2))

  module GenericTests
    extend ActiveSupport::Testing::Declarative

    test "worker process blocks a path traversal attack" do
      response = trigger_attack

      assert_equal "500", response.code

      body = JSON.parse(response.body)

      assert_not_nil body["error"]
    end

    test "worker process reports a detected_attack event for a path traversal attack" do
      # Settle first so our baseline is clean regardless of what ran before us
      # letting us assert an exact count below.
      sleep 0.5

      baseline = received_events(type: "detected_attack").length

      trigger_attack

      fresh = wait_for_event(type: "detected_attack", after_index: baseline, timeout: 5)

      assert_equal 1, fresh.length, "Expected exactly 1 detected_attack event, got #{fresh.length}"
      assert_equal "path_traversal", fresh.first.dig("attack", "kind")
    end

    test "each request from a worker produces a separate detected_attack event" do
      # Settle first so our baseline is clean regardless of what ran before us
      # letting us assert an exact count below.
      sleep 0.5

      baseline = received_events(type: "detected_attack").length

      count = 4

      count.times { trigger_attack }

      fresh = poll_until(timeout: 5) do
        events = received_events(type: "detected_attack")[baseline..]
        events if events.length >= count
      end

      assert_equal count, fresh.length, "Expected exactly #{count} detected_attack events, got #{fresh.length}"
    end

    test "worker processes pick up updated settings" do
      configure_mock("blockedUserIds" => ["test-user"])

      responses_by_pid = poll_responses_by_pid(WORKER_COUNT, timeout: 10) do
        response = rails_get("/test/worker_process")
        response if JSON.parse(response.body)["blockedUserIds"] == ["test-user"]
      end

      assert_equal WORKER_COUNT, responses_by_pid.size, "Expected requests to hit both worker processes"
    end

    private

    def trigger_attack
      rails_get("/test/path_traversal?path=../../../../etc/passwd")
    end

    # Polls until a qualifying response has been seen from at least +count+
    # distinct worker PIDs (identified via the X-Worker-Pid response header),
    # accumulating the latest qualifying response per PID so that callers can
    # perform any further processing.
    #
    # @param count [Integer] number of distinct worker PIDs to wait for
    # @param timeout [Numeric] maximum seconds to wait before raising
    # @yieldreturn [Net::HTTPResponse, nil] the response if it qualifies,
    #   or nil if it does not qualify
    # @return [Hash] the latest qualifying response, keyed by worker PID
    # @raise [RuntimeError] if not seen from +count+ PIDs within +timeout+ seconds
    def poll_responses_by_pid(count, timeout: 5)
      responses_by_pid = {}

      poll_until(timeout: timeout) do
        response = yield
        next unless response

        responses_by_pid[response["X-Worker-Pid"]] = response

        responses_by_pid.size >= count
      end

      responses_by_pid
    end
  end

  class SharedModeTest < ActiveSupport::TestCase
    include RailsServerHelpers
    include MockServerHelpers
    include GenericTests

    parallelize(workers: 1)

    setup { skip if ENV["AIKIDO_AGENT_MODE"] == "per_worker" }

    test "worker IPC connection stays alive across keepalive intervals" do
      # Wait for at least one keepalive event.
      sleep 5

      responses_by_pid = poll_responses_by_pid(WORKER_COUNT, timeout: 5) { rails_get("/test/worker_process") }

      assert_equal WORKER_COUNT, responses_by_pid.size, "Expected requests to hit both worker processes"
    end

    test "worker collector events are aggregated into the parent's heartbeat" do
      # Settle first so our baseline is clean regardless of what ran before us
      # letting us assert an exact count below.
      sleep 2

      baseline = received_events(type: "heartbeat").length

      attack_count = 0

      responses_by_pid = poll_responses_by_pid(WORKER_COUNT, timeout: 5) do
        attack_count += 1
        trigger_attack
      end

      assert_equal WORKER_COUNT, responses_by_pid.size, "Expected requests to hit both worker processes"

      heartbeats = poll_until(timeout: 10) do
        heartbeats = received_events(type: "heartbeat")[baseline..].map { |h| h.dig("stats", "requests", "attacksDetected") }
        heartbeats if heartbeats.sum { |a| a["total"].to_i } == attack_count
      end

      assert_equal attack_count, heartbeats.sum { |a| a["total"].to_i }
      assert_equal attack_count, heartbeats.sum { |a| a["blocked"].to_i }
    end

    test "parent heartbeat reports bodyless GETs without body metadata" do
      baseline = received_events(type: "heartbeat").length

      2.times do
        response = rails_get("/test/bodyless_request", headers: {"Content-Type" => "application/json"})
        assert_equal "200", response.code
      end

      routes = poll_until do
        routes = received_events(type: "heartbeat").drop(baseline)
          .flat_map { |event| event.fetch("routes") }
          .select { |route| route["method"] == "GET" && route["path"] == "/test/bodyless_request(.:format)" }
        routes if routes.sum { |route| route.fetch("hits") } >= 2
      end

      assert_equal 2, routes.sum { |route| route.fetch("hits") }
      routes.each { |route| assert_equal({}, route.fetch("apispec")) }
    end

    test "worker process enforces rate limits shared across workers" do
      configure_mock(
        "endpoints" => [{
          "method" => "GET",
          "route" => "/test/rate_limit(.:format)",
          "rateLimiting" => {
            "enabled" => true,
            "maxRequests" => 2,
            "windowSizeInMS" => 60_000
          }
        }]
      )

      # Wait for settings to propagate.
      sleep 2.5

      responses = 3.times.map { rails_get("/test/rate_limit") }
      assert_equal "200", responses[0].code
      assert_equal "200", responses[1].code
      assert_equal "429", responses[2].code
    end
  end

  class PerWorkerModeTest < ActiveSupport::TestCase
    include RailsServerHelpers
    include MockServerHelpers
    include GenericTests

    parallelize(workers: 1)

    setup { skip unless ENV["AIKIDO_AGENT_MODE"] == "per_worker" }

    test "worker collector events are reported via each worker's own heartbeat" do
      # Trigger both workers to fork now, so heartbeats fire predictably.
      poll_responses_by_pid(WORKER_COUNT, timeout: 10) { rails_get("/test/worker_process") }

      # Wait for settings fetch to finish.
      sleep 2

      baseline = received_events(type: "heartbeat").length

      attack_count = 0

      responses_by_pid = poll_responses_by_pid(WORKER_COUNT, timeout: 5) do
        attack_count += 1
        trigger_attack
      end

      assert_equal WORKER_COUNT, responses_by_pid.size, "Expected requests to hit both worker processes"

      heartbeats = poll_until(timeout: 15) do
        heartbeats = received_events(type: "heartbeat")[baseline..].map { |h| h.dig("stats", "requests", "attacksDetected") }
        heartbeats if heartbeats.sum { |a| a["total"].to_i } >= attack_count
      end

      assert_operator heartbeats.sum { |a| a["total"].to_i }, :>=, attack_count
      assert_operator heartbeats.sum { |a| a["blocked"].to_i }, :>=, attack_count
    end

    test "worker process enforces rate limits locally per worker" do
      configure_mock(
        "endpoints" => [{
          "method" => "GET",
          "route" => "/test/rate_limit(.:format)",
          "rateLimiting" => {
            "enabled" => true,
            "maxRequests" => 2,
            "windowSizeInMS" => 60_000
          }
        }]
      )

      # Wait for settings to propagate.
      sleep 2.5

      responses_by_pid = Hash.new { |h, k| h[k] = [] }

      poll_until(timeout: 15, interval: 0) do
        response = rails_get("/test/rate_limit")

        responses_by_pid[response["X-Worker-Pid"]] << response.code

        responses_by_pid.size >= WORKER_COUNT && responses_by_pid.values.all? { |codes| codes.length >= 3 }
      end

      responses_by_pid.each do |pid, codes|
        assert_equal ["200", "200", "429"], codes.first(3),
          "expected worker #{pid} to enforce its own 2-request limit independently of other workers"
      end
    end
  end
end
