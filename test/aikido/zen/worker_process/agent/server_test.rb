# frozen_string_literal: true

require "test_helper"

class Aikido::Zen::WorkerProcess::Agent::ServerTest < ActiveSupport::TestCase
  setup do
    @server = Aikido::Zen::WorkerProcess::Agent::Server.new
  end

  teardown do
    @server.stop if @server.started?
  end

  test "#started? returns false before #start is called" do
    refute @server.started?
  end

  test "#started? returns true after #start is called" do
    @server.start

    assert @server.started?
  end

  test "#close causes subsequent connection attempts to fail" do
    @server.start
    @server.close

    assert_raises(Errno::ECONNREFUSED) do
      Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)
    end
  end

  test "#close does not stop the server" do
    @server.start
    @server.close

    assert @server.started?
  end

  test "#close does not disconnect existing clients" do
    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    @server.close

    assert_nil client.invoke("ping", 2.0)
  ensure
    client.stop
  end

  test "#start marks the server as started and exposes host and port" do
    @server.start

    assert @server.started?
    assert_equal "127.0.0.1", @server.host
    assert_operator @server.port, :>, 0
  end

  test "#stop marks the server as stopped" do
    @server.start
    @server.stop

    refute @server.started?
  end

  test "ping handler returns nil" do
    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)
    assert_nil client.invoke("ping", 2.0)
  ensure
    client.stop
  end

  test "updated_settings handler returns nil config and firewall_lists when cache is empty" do
    Aikido::Zen.api_cache.runtime_config = nil
    Aikido::Zen.api_cache.runtime_firewall_lists = nil

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    result = client.invoke("updated_settings", 2.0)

    assert_nil result["config"]
    assert_nil result["firewall_lists"]
  ensure
    client.stop
  end

  test "updated_settings handler returns cached config and firewall_lists" do
    config = {"configUpdatedAt" => 1234567890}
    firewall_lists = {"blockedIPAddresses" => []}

    Aikido::Zen.api_cache.runtime_config = config
    Aikido::Zen.api_cache.runtime_firewall_lists = firewall_lists

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    result = client.invoke("updated_settings", 2.0)

    assert_equal config, result["config"]
    assert_equal firewall_lists, result["firewall_lists"]
  ensure
    client.stop
  end

  test "#updated_settings returns nil config and firewall_lists when cache is empty" do
    Aikido::Zen.api_cache.runtime_config = nil
    Aikido::Zen.api_cache.runtime_firewall_lists = nil

    settings = @server.updated_settings

    assert_nil settings["config"]
    assert_nil settings["firewall_lists"]
  end

  test "#updated_settings returns cached config and firewall_lists" do
    config = {"configUpdatedAt" => 1234567890}
    firewall_lists = {"blockedIPAddresses" => []}

    Aikido::Zen.api_cache.runtime_config = config
    Aikido::Zen.api_cache.runtime_firewall_lists = firewall_lists

    settings = @server.updated_settings

    assert_equal config, settings["config"]
    assert_equal firewall_lists, settings["firewall_lists"]
  end

  test "#updated_settings includes config_generation and firewall_lists_generation" do
    Aikido::Zen.api_cache.runtime_config = {"configUpdatedAt" => 1234567890}
    Aikido::Zen.api_cache.runtime_firewall_lists = {"blockedIPAddresses" => []}

    settings = @server.updated_settings

    assert_equal Aikido::Zen.api_cache.runtime_config_generation, settings["config_generation"]
    assert_equal Aikido::Zen.api_cache.runtime_firewall_lists_generation, settings["firewall_lists_generation"]
  end

  test "#updated_settings does not include config when the generation is unchanged" do
    Aikido::Zen.api_cache.runtime_config = {"configUpdatedAt" => 1234567890}
    current_generation = Aikido::Zen.api_cache.runtime_config_generation

    settings = @server.updated_settings(current_generation)

    refute settings.key?("config")
    refute settings.key?("config_generation")
  end

  test "#updated_settings includes config again once it changes" do
    Aikido::Zen.api_cache.runtime_config = {"configUpdatedAt" => 1}
    stale_generation = Aikido::Zen.api_cache.runtime_config_generation

    Aikido::Zen.api_cache.runtime_config = {"configUpdatedAt" => 2}

    settings = @server.updated_settings(stale_generation)

    assert_equal({"configUpdatedAt" => 2}, settings["config"])
    assert_equal Aikido::Zen.api_cache.runtime_config_generation, settings["config_generation"]
  end

  test "updated_settings handler does not include config when the generation is unchanged" do
    Aikido::Zen.api_cache.runtime_config = {"configUpdatedAt" => 1234567890}
    Aikido::Zen.api_cache.runtime_firewall_lists = {"blockedIPAddresses" => []}

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    result = client.invoke("updated_settings", 2.0, Aikido::Zen.api_cache.runtime_config_generation)

    refute result.key?("config")
    refute result.key?("config_generation")
    assert result.key?("firewall_lists")
  ensure
    client.stop
  end

  test "#updated_settings does not include firewall_lists when the generation is unchanged" do
    Aikido::Zen.api_cache.runtime_firewall_lists = {"blockedIPAddresses" => []}
    current_generation = Aikido::Zen.api_cache.runtime_firewall_lists_generation

    settings = @server.updated_settings(nil, current_generation)

    refute settings.key?("firewall_lists")
    refute settings.key?("firewall_lists_generation")
  end

  test "#updated_settings includes firewall_lists again once it changes" do
    Aikido::Zen.api_cache.runtime_firewall_lists = {"blockedIPAddresses" => []}
    stale_generation = Aikido::Zen.api_cache.runtime_firewall_lists_generation

    Aikido::Zen.api_cache.runtime_firewall_lists = {"blockedIPAddresses" => ["1.2.3.4"]}

    settings = @server.updated_settings(nil, stale_generation)

    assert_equal({"blockedIPAddresses" => ["1.2.3.4"]}, settings["firewall_lists"])
    assert_equal Aikido::Zen.api_cache.runtime_firewall_lists_generation, settings["firewall_lists_generation"]
  end

  test "updated_settings handler does not include firewall_lists when the generation is unchanged" do
    Aikido::Zen.api_cache.runtime_config = {"configUpdatedAt" => 1234567890}
    Aikido::Zen.api_cache.runtime_firewall_lists = {"blockedIPAddresses" => []}

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    result = client.invoke("updated_settings", 2.0, nil, Aikido::Zen.api_cache.runtime_firewall_lists_generation)

    refute result.key?("firewall_lists")
    refute result.key?("firewall_lists_generation")
    assert result.key?("config")
  ensure
    client.stop
  end

  test "workers receive Sidequest IP changes without resending a known snapshot" do
    sidequest = Aikido::Zen.sidequest
    sidequest.apply_config(
      "updatedAt" => 1, "enabled" => true, "sidequestIPs" => ["192.0.2.1"],
      "responseTimeoutMs" => 1000, "maxBodySizeBytes" => 4096, "maxInflightRequests" => 1
    )

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)
    before = client.invoke("updated_settings", 2.0).fetch("sidequest")
    assert_equal ["192.0.2.1"], before["sidequestIPs"]
    refute client.invoke("updated_settings", 2.0, nil, nil, before["updatedAt"]).key?("sidequest")

    sidequest.apply_ip_changes("updatedAt" => 2, "added" => ["192.0.2.2"], "removed" => ["192.0.2.1"])
    after = client.invoke("updated_settings", 2.0, nil, nil, before["updatedAt"]).fetch("sidequest")
    assert_equal ["192.0.2.2"], after["sidequestIPs"]
    assert_equal 2, after["updatedAt"]
  ensure
    client&.stop
  end

  test "send_collector_events handler pushes events into the collector" do
    input_events = Array.new(3) { Aikido::Zen::Collector::Events::TrackRequest.new }
    input_events_data = input_events.map(&:as_json)

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    assert_nil client.invoke("send_collector_events", 2.0, input_events_data)

    output_events = Aikido::Zen.collector.flush_events

    assert_equal input_events_data, output_events.map(&:as_json)
  ensure
    client.stop
  end

  test "#send_collector_events pushes events into the collector" do
    input_events = Array.new(3) { Aikido::Zen::Collector::Events::TrackRequest.new }
    input_events_data = input_events.map(&:as_json)

    @server.send_collector_events(input_events_data)

    output_events = Aikido::Zen.collector.flush_events
    assert_equal input_events_data, output_events.map(&:as_json)
  end

  test "calculate_rate_limits handler returns nil when rate limiting returns no result" do
    route_data = {"method" => "GET", "path" => "/test"}

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    result = client.invoke("calculate_rate_limits", 2.0, route_data, "1.2.3.4", nil)

    assert_nil result
  ensure
    client.stop
  end

  test "calculate_rate_limits handler returns the serialized result when rate limiting is enabled" do
    route = Aikido::Zen::Route.new(verb: "GET", path: "/test")

    endpoints = Aikido::Zen.runtime_settings.endpoints.send(:to_h)
    endpoints[route] = Aikido::Zen::RuntimeSettings::ProtectionSettings.from_json(
      "forceProtectionOff" => false,
      "allowedIPAddresses" => [],
      "rateLimiting" => {"enabled" => true, "maxRequests" => 3, "windowSizeInMS" => 5000}
    )

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    route_data = {"method" => "GET", "path" => "/test"}
    result = client.invoke("calculate_rate_limits", 2.0, route_data, "1.2.3.4", nil)

    refute_nil result
    assert_equal false, result["throttled"]
  ensure
    client.stop
  end

  test "calculate_rate_limits handler returns the serialized result when rate limiting is enabled for a rate limiting group" do
    route = Aikido::Zen::Route.new(verb: "GET", path: "/test")

    endpoints = Aikido::Zen.runtime_settings.endpoints.send(:to_h)
    endpoints[route] = Aikido::Zen::RuntimeSettings::ProtectionSettings.from_json(
      "forceProtectionOff" => false,
      "allowedIPAddresses" => [],
      "rateLimiting" => {"enabled" => true, "maxRequests" => 3, "windowSizeInMS" => 5000}
    )

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    route_data = {"method" => "GET", "path" => "/test"}
    result = client.invoke("calculate_rate_limits", 2.0, route_data, "1.2.3.4", nil, "123")

    refute_nil result
    assert_equal false, result["throttled"]
    assert_equal "group:123", result["discriminator"]
  ensure
    client.stop
  end

  test "#calculate_rate_limits works without an actor or rate limiting group" do
    route_data = {"method" => "GET", "path" => "/test"}

    assert_nil @server.calculate_rate_limits(route_data, "1.2.3.4", nil, nil)
  end

  test "#calculate_rate_limits works with an actor" do
    route_data = {"method" => "GET", "path" => "/test"}
    now_ms = Time.now.to_i * 1000
    actor_data = {"id" => "user1", "name" => "Test User", "firstSeenAt" => now_ms, "lastSeenAt" => now_ms}

    assert_nil @server.calculate_rate_limits(route_data, "1.2.3.4", actor_data, nil)
  end

  test "#calculate_rate_limits works with a rate limiting group" do
    route_data = {"method" => "GET", "path" => "/test"}

    assert_nil @server.calculate_rate_limits(route_data, "1.2.3.4", nil, "123")
  end

  test "#calculate_rate_limits passes the deserialized route, ip, actor and rate_limiting_group to the rate limiter" do
    route_data = {"method" => "GET", "path" => "/test"}
    now_ms = Time.now.to_i * 1000
    actor_data = {"id" => "user1", "name" => "Test User", "firstSeenAt" => now_ms, "lastSeenAt" => now_ms}

    received_request = nil
    capture_request = ->(request) {
      received_request = request
      nil
    }

    Aikido::Zen.rate_limiter.stub(:calculate_rate_limits, capture_request) do
      @server.calculate_rate_limits(route_data, "1.2.3.4", actor_data, "123")
    end

    assert_instance_of Aikido::Zen::Route, received_request.route
    assert_equal "GET", received_request.route.verb
    assert_equal "/test", received_request.route.path
    assert_equal "1.2.3.4", received_request.client_ip
    assert_instance_of Aikido::Zen::Actor, received_request.actor
    assert_equal "user1", received_request.actor.id
    assert_equal "123", received_request.rate_limiting_group
  end

  test "#calculate_rate_limits passes nil as the actor to the rate limiter when none is given" do
    route_data = {"method" => "GET", "path" => "/test"}

    received_actor = :not_set
    capture_actor = ->(request) {
      received_actor = request.actor
      nil
    }

    Aikido::Zen.rate_limiter.stub(:calculate_rate_limits, capture_actor) do
      @server.calculate_rate_limits(route_data, "1.2.3.4", nil, nil)
    end

    assert_nil received_actor
  end

  test "#calculate_rate_limits passes the rate limiting group to the rate limiter" do
    route_data = {"method" => "GET", "path" => "/test"}

    received_group = :not_set
    capture_group = ->(request) {
      received_group = request.rate_limiting_group
      nil
    }

    Aikido::Zen.rate_limiter.stub(:calculate_rate_limits, capture_group) do
      @server.calculate_rate_limits(route_data, "1.2.3.4", nil, "123")
    end

    assert_equal "123", received_group
  end

  test "#calculate_rate_limits passes nil as the rate limiting group to the rate limiter when none is given" do
    route_data = {"method" => "GET", "path" => "/test"}
    now_ms = Time.now.to_i * 1000
    actor_data = {"id" => "user1", "name" => "Test User", "firstSeenAt" => now_ms, "lastSeenAt" => now_ms}

    received_group = :not_set
    capture_group = ->(request) {
      received_group = request.rate_limiting_group
      nil
    }

    Aikido::Zen.rate_limiter.stub(:calculate_rate_limits, capture_group) do
      @server.calculate_rate_limits(route_data, "1.2.3.4", actor_data, nil)
    end

    assert_nil received_group
  end

  test "record_attack_wave handler returns false when the threshold has not been reached" do
    Aikido::Zen.config.attack_wave_threshold = 3

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    refute client.invoke("record_attack_wave", 2.0, "1.2.3.4", "GET", "/.config")
  ensure
    client.stop
  end

  test "record_attack_wave handler returns true once the threshold is reached" do
    Aikido::Zen.config.attack_wave_threshold = 1

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    assert client.invoke("record_attack_wave", 2.0, "1.2.3.4", "GET", "/.config")
  ensure
    client.stop
  end

  test "#record_attack_wave records the sample against the shared detector" do
    Aikido::Zen.config.attack_wave_threshold = 1

    assert @server.record_attack_wave("1.2.3.4", "GET", "/.config")
    assert Aikido::Zen.attack_wave_detector.flagged?("1.2.3.4")
  end

  test "record_attack_wave handler returns the accumulated samples once the threshold is reached" do
    Aikido::Zen.config.attack_wave_threshold = 2

    @server.start
    client = Aikido::Zen::RPC::Client.start(Aikido::Zen.secret, @server.host, @server.port)

    refute client.invoke("record_attack_wave", 2.0, "1.2.3.4", "GET", "/.config")

    result = client.invoke("record_attack_wave", 2.0, "1.2.3.4", "GET", "/.git/config")

    assert_equal [
      {"method" => "GET", "url" => "/.config"},
      {"method" => "GET", "url" => "/.git/config"}
    ], result
  ensure
    client.stop
  end
end
