# frozen_string_literal: true

require "test_helper"

class Aikido::Zen::WorkerProcess::Agent::ClientTest < ActiveSupport::TestCase
  include WorkerHelpers

  class MockRPCClient
    attr_reader :started, :stopped, :closed, :invoke_calls, :invoke_results

    def initialize
      @started = false
      @stopped = false
      @closed = false
      @invoke_calls = []
      @invoke_results = {}
    end

    def start(&block)
      @started = true

      block&.call
    end

    def stop
      @stopped = true
    end

    def close
      @closed = true
    end

    def invoke(name, *args, timeout: nil)
      @invoke_calls << [name, args]
      @invoke_results[name]
    end
  end

  KEEPALIVE_INTERVAL = Aikido::Zen::WorkerProcess::Agent::Client::KEEPALIVE_INTERVAL

  def build_agent(invoke_results = {})
    client = MockRPCClient.new
    client.invoke_results.merge!(invoke_results)

    Aikido::Zen::RPC::Client.stub(:new, client) do
      collector = Minitest::Mock.new
      worker = MockWorker.new
      keepalive_worker = MockWorker.new

      # Ignore the actual delay before polling starts.
      def worker.delay(*)
        yield
      end

      agent = Aikido::Zen::WorkerProcess::Agent::Client.new(
        "127.0.0.1",
        12345,
        config: Aikido::Zen.config,
        worker: worker,
        keepalive_worker: keepalive_worker,
        collector: collector,
        polling_interval: 10,
        heartbeat_interval: 10
      )
      agent.start

      yield agent, worker, collector, client, keepalive_worker
    end
  end

  test "no tasks are scheduled before #start" do
    client = MockRPCClient.new
    Aikido::Zen::RPC::Client.stub(:new, client) do
      worker = MockWorker.new
      keepalive_worker = MockWorker.new
      Aikido::Zen::WorkerProcess::Agent::Client.new(
        "127.0.0.1", 12345, worker: worker, keepalive_worker: keepalive_worker
      )
      assert_empty worker.jobs
      assert_empty keepalive_worker.jobs
    end
  end

  test "#close does not stop the RPC client or shutdown the worker" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client, keepalive_worker|
      agent.close

      assert client.closed
      refute client.stopped
      assert worker.jobs.all?(&:running?)
      assert keepalive_worker.jobs.all?(&:running?)
    end
  end

  test "#start connects the RPC client and schedules three tasks across two workers" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client, keepalive_worker|
      assert client.started
      assert_equal 2, worker.jobs.size
      assert_equal 1, keepalive_worker.jobs.size
    end
  end

  test "#start delays the first poll to reduce the chance of workers polling in lockstep" do
    client = MockRPCClient.new
    client.invoke_results["updated_settings"] = {}

    Aikido::Zen::RPC::Client.stub(:new, client) do
      worker = MockWorker.new
      keepalive_worker = MockWorker.new

      agent = Aikido::Zen::WorkerProcess::Agent::Client.new(
        "127.0.0.1",
        12345,
        config: Aikido::Zen.config,
        worker: worker,
        keepalive_worker: keepalive_worker,
        collector: Minitest::Mock.new,
        polling_interval: 10,
        polling_jitter: 5,
        heartbeat_interval: 10
      )
      agent.start

      assert_equal 1, worker.delayed.size
      assert_includes 1..5, worker.delayed.first.initial_delay
    end
  end

  test "#start does not delay the first poll when polling_jitter is 0" do
    client = MockRPCClient.new
    client.invoke_results["updated_settings"] = {}

    Aikido::Zen::RPC::Client.stub(:new, client) do
      worker = MockWorker.new
      keepalive_worker = MockWorker.new

      agent = Aikido::Zen::WorkerProcess::Agent::Client.new(
        "127.0.0.1",
        12345,
        config: Aikido::Zen.config,
        worker: worker,
        keepalive_worker: keepalive_worker,
        collector: Minitest::Mock.new,
        polling_interval: 10,
        polling_jitter: 0,
        heartbeat_interval: 10
      )
      agent.start

      assert_equal 0, worker.delayed.first.initial_delay
    end
  end

  test "#start handles nil settings from parent gracefully" do
    build_agent("updated_settings" => nil) do |agent|
      pass
    end
  end

  test "#start applies initial settings from parent" do
    config_data = {"configUpdatedAt" => 0, "heartbeatIntervalInMS" => 60_000,
                   "endpoints" => [], "blockedUserIds" => [], "allowedIPAddresses" => [],
                   "receivedAnyStats" => false, "block" => false,
                   "blockNewOutgoingRequests" => false, "domains" => {},
                   "excludedUserIdsFromRateLimiting" => []}
    firewall_data = {"blockedUserAgents" => nil, "monitoredUserAgents" => nil,
                     "userAgentDetails" => [], "blockedIPAddresses" => [],
                     "allowedIPAddresses" => [], "monitoredIPAddresses" => []}

    build_agent("updated_settings" => {"config" => config_data, "firewall_lists" => firewall_data}) do
      assert_equal 60, Aikido::Zen.runtime_settings.heartbeat_interval
    end
  end

  test "#stop does stop the RPC client and does shut down the worker" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client, keepalive_worker|
      agent.stop

      assert client.stopped
      assert worker.jobs.none?(&:running?)
      assert keepalive_worker.jobs.none?(&:running?)
    end
  end

  test "#send_collector_events flushes the collector and sends events to the parent" do
    events = Array.new(3) { Aikido::Zen::Collector::Events::TrackRequest.new }

    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      collector.expect(:flush_events, events)
      agent.send_collector_events

      assert_mock collector
    end
  end

  test "#send_collector_events logs an error when the RPC call raises" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      collector.expect(:flush_events, [])

      client.stub(:invoke, ->(*) { raise "boom" }) do
        agent.send_collector_events

        assert_logged :error, /failed to send collector events to parent: boom/
      end
    end
  end

  MockRequest = Struct.new(:route, :client_ip, :actor, :rate_limiting_group)

  test "#calculate_rate_limits returns nil when the parent returns no result" do
    build_agent("updated_settings" => {}, "calculate_rate_limits" => nil) do |agent|
      request = MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        nil
      )

      assert_nil agent.calculate_rate_limits(request)
    end
  end

  test "#calculate_rate_limits serializes the actor when one is present" do
    build_agent("updated_settings" => {}, "calculate_rate_limits" => nil) do |agent|
      request = MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        Aikido::Zen::Actor.new(id: "user-1", name: "Alice")
      )

      assert_nil agent.calculate_rate_limits(request)
    end
  end

  test "#calculate_rate_limits sends the rate limiting group when one is present" do
    build_agent("updated_settings" => {}, "calculate_rate_limits" => nil) do |agent, worker, collector, client|
      request = MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        nil,
        "123"
      )

      agent.calculate_rate_limits(request)

      name, args = client.invoke_calls.find { |call_name, _| call_name == "calculate_rate_limits" }
      assert_equal "calculate_rate_limits", name
      assert_equal "123", args.last
    end
  end

  test "#calculate_rate_limits sends a nil rate limiting group when none is present" do
    build_agent("updated_settings" => {}, "calculate_rate_limits" => nil) do |agent, worker, collector, client|
      request = MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        nil,
        nil
      )

      agent.calculate_rate_limits(request)

      name, args = client.invoke_calls.find { |call_name, _| call_name == "calculate_rate_limits" }
      assert_equal "calculate_rate_limits", name
      assert_nil args.last
    end
  end

  test "#calculate_rate_limits logs and re-raises when the RPC call raises" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      request = MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        nil
      )

      client.stub(:invoke, ->(*) { raise "RPC error" }) do
        err = assert_raises(RuntimeError) { agent.calculate_rate_limits(request) }
        assert_equal "RPC error", err.message
        assert_logged :error, /failed to get rate limits from parent/i
      end
    end
  end

  test "#calculate_rate_limits parses the result returned by the parent" do
    result_data = {
      "throttled" => false,
      "discriminator" => "1.2.3.4",
      "current_requests" => 1,
      "max_requests" => 100,
      "time_remaining" => 60
    }

    build_agent("updated_settings" => {}, "calculate_rate_limits" => result_data) do |agent|
      request = MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        nil
      )

      result = agent.calculate_rate_limits(request)

      assert_instance_of Aikido::Zen::RateLimiter::Result, result
      refute result.throttled?
      assert_equal "1.2.3.4", result.discriminator
    end
  end

  test "#record_attack_wave returns nil when the threshold has not been reached" do
    build_agent("updated_settings" => {}, "record_attack_wave" => nil) do |agent|
      sample = Aikido::Zen::AttackWave::Sample.new(verb: "GET", path: "/.config")

      assert_nil agent.record_attack_wave("1.2.3.4", sample)
    end
  end

  test "#record_attack_wave parses the samples returned by the parent once the threshold is reached" do
    result_data = [{"method" => "GET", "url" => "/.config"}]

    build_agent("updated_settings" => {}, "record_attack_wave" => result_data) do |agent|
      sample = Aikido::Zen::AttackWave::Sample.new(verb: "GET", path: "/.config")

      samples = agent.record_attack_wave("1.2.3.4", sample)

      assert_equal [Aikido::Zen::AttackWave::Sample.new(verb: "GET", path: "/.config")], samples
    end
  end

  test "#record_attack_wave logs and re-raises when the RPC call raises" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      sample = Aikido::Zen::AttackWave::Sample.new(verb: "GET", path: "/.config")

      client.stub(:invoke, ->(*) { raise "RPC error" }) do
        err = assert_raises(RuntimeError) { agent.record_attack_wave("1.2.3.4", sample) }
        assert_equal "RPC error", err.message
        assert_logged :error, /failed to record attack wave sample with parent/i
      end
    end
  end

  test "the scheduled keepalive task pings the parent" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client, keepalive_worker|
      assert_nothing_raised { keepalive_worker.jobs[0].task.call }
    end
  end

  test "the scheduled keepalive task logs an error when the RPC call raises" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client, keepalive_worker|
      client.stub(:invoke, ->(*) { raise "boom" }) do
        keepalive_worker.jobs[0].task.call

        assert_logged :error, /keepalive failed: boom/
      end
    end
  end

  test "the scheduled polling task updates settings from the parent" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      assert_nothing_raised { worker.jobs[0].task.call }
    end
  end

  test "the scheduled polling task logs a debug message when settings change" do
    config_data = {
      "configUpdatedAt" => 0,
      "heartbeatIntervalInMS" => 60_000,
      "endpoints" => [],
      "blockedUserIds" => [],
      "allowedIPAddresses" => [],
      "receivedAnyStats" => false,
      "block" => false,
      "blockNewOutgoingRequests" => false,
      "domains" => {},
      "excludedUserIdsFromRateLimiting" => []
    }

    firewall_data = {
      "blockedUserAgents" => nil,
      "monitoredUserAgents" => nil,
      "userAgentDetails" => [],
      "blockedIPAddresses" => [],
      "allowedIPAddresses" => [],
      "monitoredIPAddresses" => []
    }

    build_agent("updated_settings" => {
      "config" => config_data,
      "config_generation" => 5,
      "firewall_lists" => firewall_data,
      "firewall_lists_generation" => 9
    }) do |agent, worker, collector, client|
      worker.jobs[0].task.call

      assert_logged :debug, /starting runtime settings update/
      assert_logged :debug, /finished runtime settings update/
    end
  end

  test "the scheduled polling task does not log when settings are unchanged" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      worker.jobs[0].task.call

      refute_logged :debug, /runtime settings update/
    end
  end

  test "the scheduled polling task sends the known generations to the parent" do
    config_data = {
      "configUpdatedAt" => 0,
      "heartbeatIntervalInMS" => 60_000,
      "endpoints" => [],
      "blockedUserIds" => [],
      "allowedIPAddresses" => [],
      "receivedAnyStats" => false,
      "block" => false,
      "blockNewOutgoingRequests" => false,
      "domains" => {},
      "excludedUserIdsFromRateLimiting" => []
    }

    firewall_data = {
      "blockedUserAgents" => nil,
      "monitoredUserAgents" => nil,
      "userAgentDetails" => [],
      "blockedIPAddresses" => [],
      "allowedIPAddresses" => [],
      "monitoredIPAddresses" => []
    }

    build_agent("updated_settings" => {
      "config" => config_data,
      "config_generation" => 5,
      "firewall_lists" => firewall_data,
      "firewall_lists_generation" => 9
    }) do |agent, worker, collector, client|
      worker.jobs[0].task.call

      _name, args = client.invoke_calls.last
      assert_equal [KEEPALIVE_INTERVAL, 5, 9, nil], args
    end
  end

  test "the scheduled polling task does not request a firewall_lists payload again if applying it raises" do
    build_agent("updated_settings" => {
      "firewall_lists" => {},
      "firewall_lists_generation" => 9
    }) do |agent, worker, collector, client|
      Aikido::Zen.firewall.stub :update_from_json, ->(*) { raise "boom" } do
        worker.jobs[0].task.call
      end

      assert_logged :error, /failed to get settings from parent: boom/

      _name, args = client.invoke_calls.last
      assert_equal [KEEPALIVE_INTERVAL, nil, 9, nil], args
    end
  end

  test "the scheduled polling task applies config without firewall_lists" do
    config_data = {
      "configUpdatedAt" => 0,
      "heartbeatIntervalInMS" => 60_000,
      "endpoints" => [],
      "blockedUserIds" => [],
      "allowedIPAddresses" => [],
      "receivedAnyStats" => false,
      "block" => false,
      "blockNewOutgoingRequests" => false,
      "domains" => {},
      "excludedUserIdsFromRateLimiting" => []
    }

    build_agent("updated_settings" => {
      "config" => config_data,
      "config_generation" => 5
    }) do |agent, worker, collector, client|
      worker.jobs[0].task.call

      assert_equal 60, Aikido::Zen.runtime_settings.heartbeat_interval

      _name, args = client.invoke_calls.last
      assert_equal [KEEPALIVE_INTERVAL, 5, nil, nil], args
    end
  end

  test "the scheduled polling task applies firewall_lists without config" do
    firewall_data = {
      "blockedUserAgents" => nil,
      "monitoredUserAgents" => nil,
      "userAgentDetails" => [],
      "blockedIPAddresses" => [],
      "allowedIPAddresses" => [],
      "monitoredIPAddresses" => []
    }

    build_agent("updated_settings" => {
      "firewall_lists" => firewall_data,
      "firewall_lists_generation" => 9
    }) do |agent, worker, collector, client|
      worker.jobs[0].task.call

      _name, args = client.invoke_calls.last
      assert_equal [KEEPALIVE_INTERVAL, nil, 9, nil], args
    end
  end

  test "the scheduled polling task applies a Sidequest config even when nothing else changed" do
    payload = {
      "updatedAt" => 1, "enabled" => true, "sidequestIPs" => ["192.0.2.1"],
      "responseTimeoutMs" => 1000, "maxBodySizeBytes" => 4096, "maxInflightRequests" => 1
    }

    build_agent("updated_settings" => {"sidequest" => payload}) do |agent, worker, collector, client|
      assert Aikido::Zen.sidequest.admit(payload["sidequestIPs"].first) { true }

      worker.jobs[0].task.call
      assert_equal [KEEPALIVE_INTERVAL, nil, nil, payload["updatedAt"]], client.invoke_calls.last[1]
    end
  end

  test "the scheduled polling task keeps the known generations when settings are unchanged" do
    config_data = {
      "configUpdatedAt" => 0,
      "heartbeatIntervalInMS" => 60_000,
      "endpoints" => [],
      "blockedUserIds" => [],
      "allowedIPAddresses" => [],
      "receivedAnyStats" => false,
      "block" => false,
      "blockNewOutgoingRequests" => false,
      "domains" => {},
      "excludedUserIdsFromRateLimiting" => []
    }

    firewall_data = {
      "blockedUserAgents" => nil,
      "monitoredUserAgents" => nil,
      "userAgentDetails" => [],
      "blockedIPAddresses" => [],
      "allowedIPAddresses" => [],
      "monitoredIPAddresses" => []
    }

    build_agent("updated_settings" => {
      "config" => config_data,
      "config_generation" => 5,
      "firewall_lists" => firewall_data,
      "firewall_lists_generation" => 9
    }) do |agent, worker, collector, client|
      client.invoke_results["updated_settings"] = {}

      assert_nothing_raised { worker.jobs[0].task.call }

      _name, args = client.invoke_calls.last
      assert_equal [KEEPALIVE_INTERVAL, 5, 9, nil], args
    end
  end

  test "the scheduled polling task logs an error when the RPC call raises" do
    build_agent("updated_settings" => {}) do |agent, worker, collector, client|
      client.stub(:invoke, ->(*) { raise "boom" }) do
        worker.jobs[0].task.call

        assert_logged :error, /failed to get settings from parent: boom/
      end
    end
  end
end

class Aikido::Zen::WorkerProcess::Agent::ClientIntegrationTest < ActiveSupport::TestCase
  include WorkerHelpers

  setup do
    @server = Aikido::Zen::WorkerProcess::Agent::Server.new
    @server.start
  end

  teardown do
    @server.stop if @server.started?
  end

  def in_forked_worker
    reader, writer = IO.pipe

    pid = fork do
      reader.close
      begin
        yield
        writer.write("ok")
      rescue => err
        writer.write("#{err.class}: #{err.message}")
      ensure
        writer.close
        exit!
      end
    end

    writer.close
    result = reader.read
    reader.close
    Process.waitpid(pid)

    assert_equal "ok", result
  end

  def build_client
    Aikido::Zen::WorkerProcess::Agent::Client.new(
      @server.host, @server.port,
      worker: Aikido::Zen::Worker.new,
      collector: Aikido::Zen.collector,
      polling_interval: 1,
      polling_jitter: 0
    )
  end

  MockRequest = Struct.new(:route, :client_ip, :actor, :rate_limiting_group)

  test "client receives initial runtime settings from the server on startup" do
    Aikido::Zen.api_cache.runtime_config = {
      "configUpdatedAt" => 0, "heartbeatIntervalInMS" => 90_000,
      "endpoints" => [], "blockedUserIds" => [], "allowedIPAddresses" => [],
      "receivedAnyStats" => false, "block" => false,
      "blockNewOutgoingRequests" => false, "domains" => {},
      "excludedUserIdsFromRateLimiting" => []
    }

    in_forked_worker do
      client = build_client
      client.start

      wait_until(timeout: 2) { Aikido::Zen.runtime_settings.heartbeat_interval == 90 }

      interval = Aikido::Zen.runtime_settings.heartbeat_interval
      raise "expected heartbeat_interval=90, got #{interval}" unless interval == 90
    end
  end

  test "client flushes collector events to the server" do
    in_forked_worker do
      3.times { Aikido::Zen.collector.track_request }
      client = build_client
      client.start
      client.send_collector_events
    end

    captured = []
    wait_until(timeout: 2) do
      captured.concat(Aikido::Zen.collector.flush_events)
      captured.size >= 3
    end
    assert_equal 3, captured.size, "Log: #{@log_output.string}"
  end

  test "client delegates rate-limit calculation to the server" do
    in_forked_worker do
      client = build_client
      client.start

      result = client.calculate_rate_limits(MockRequest.new(
        Aikido::Zen::Route.new(verb: "GET", path: "/test"),
        "1.2.3.4",
        nil
      ))
      raise "expected nil with no rate limit rules, got #{result.inspect}" unless result.nil?
    end
  end

  test "client delegates rate-limit calculation with a rate limiting group to the server" do
    route = Aikido::Zen::Route.new(verb: "GET", path: "/test")

    endpoints = Aikido::Zen.runtime_settings.endpoints.send(:to_h)
    endpoints[route] = Aikido::Zen::RuntimeSettings::ProtectionSettings.from_json(
      "forceProtectionOff" => false,
      "allowedIPAddresses" => [],
      "rateLimiting" => {"enabled" => true, "maxRequests" => 2, "windowSizeInMS" => 60_000}
    )

    in_forked_worker do
      client = build_client
      client.start

      # Different actors and IPs sharing a rate limiting group are throttled
      # together, as a single bucket.
      request = ->(actor_id, ip) {
        MockRequest.new(route, ip, Aikido::Zen::Actor(id: actor_id), "shared")
      }

      r1 = client.calculate_rate_limits(request.call("user1", "1.1.1.1"))
      r2 = client.calculate_rate_limits(request.call("user2", "2.2.2.2"))
      r3 = client.calculate_rate_limits(request.call("user3", "3.3.3.3"))

      raise "expected request 1 not to be throttled, got #{r1.inspect}" if r1.throttled?
      raise "expected request 2 not to be throttled, got #{r2.inspect}" if r2.throttled?
      raise "expected request 3 to be throttled, got #{r3.inspect}" unless r3.throttled?
    end
  end

  test "client reconnects and updates settings after the connection drops" do
    connections = Concurrent::AtomicFixnum.new(0)
    generations = Concurrent::AtomicFixnum.new(0)

    config = -> do
      {
        "configUpdatedAt" => 0, "heartbeatIntervalInMS" => connections.increment * 1000,
        "endpoints" => [], "blockedUserIds" => [], "allowedIPAddresses" => [],
        "receivedAnyStats" => false, "block" => false,
        "blockNewOutgoingRequests" => false, "domains" => {},
        "excludedUserIdsFromRateLimiting" => []
      }
    end

    # Simulates the config having changed every poll.
    next_generation = -> { generations.increment }

    Aikido::Zen.api_cache.stub(:runtime_config, config) do
      Aikido::Zen.api_cache.stub(:runtime_config_generation, next_generation) do
        in_forked_worker do
          client = build_client
          client.start

          wait_until(timeout: 2.0) { Aikido::Zen.runtime_settings.heartbeat_interval == 1 }

          client.instance_variable_get(:@rpc_client).instance_variable_get(:@client)
            .socket.shutdown(Socket::SHUT_RDWR)

          wait_until(timeout: 2.0) { Aikido::Zen.runtime_settings.heartbeat_interval == 2 }

          interval = Aikido::Zen.runtime_settings.heartbeat_interval
          raise "expected heartbeat_interval=2 after reconnecting, got #{interval}" unless interval == 2
        end
      end
    end
  end
end
