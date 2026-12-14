# frozen_string_literal: true

require "test_helper"

class Aikido::Zen::AgentTest < ActiveSupport::TestCase
  include WorkerHelpers

  class MockAPIClient < Aikido::Zen::APIClient
    def should_fetch_settings?
      false
    end

    def fetch_runtime_config
      {}
    end

    def fetch_runtime_firewall_lists
      {}
    end

    def report(event)
      {}
    end
  end

  class MockAPIStream < Aikido::Zen::APIStream
    def work
      nil
    end
  end

  setup do
    @config = Aikido::Zen.config
    @config.api_token = "TOKEN"
    @config.realtime_settings_updates_enabled = true
    stub_request(:get, "#{@config.api_endpoint}/api/runtime/sidequest/config").to_return(status: 204)

    @collector = Aikido::Zen.collector
    @worker = MockWorker.new
    @sidequest_worker = MockWorker.new
    @api_client = Minitest::Mock.new(MockAPIClient.new)
    @api_stream = MockAPIStream.new

    @agent = Aikido::Zen::Agent.new(
      config: @config,
      collector: @collector,
      worker: @worker,
      sidequest_worker: @sidequest_worker,
      api_client: @api_client,
      api_stream: @api_stream
    )

    @test_sink = Aikido::Zen::Sink.new("test", "test_op", scanners: [NOOP])
  end

  teardown do
    @agent.stop!
  end

  test ".start creates a new agent and immediately starts it" do
    @api_client.expect :should_fetch_settings?, false

    agent = Aikido::Zen::Agent.start(
      config: @config,
      collector: @collector,
      worker: @worker,
      sidequest_worker: @sidequest_worker,
      api_client: @api_client,
      api_stream: @api_stream
    )

    assert agent.started?
  ensure
    agent.stop!
  end

  test "knows if it has started" do
    refute @agent.started?

    @agent.start!
    assert @agent.started?

    @agent.stop!
    refute @agent.started?
  end

  test "#start! fails if attempted to start multiple times" do
    @agent.start!

    err = assert_raises Aikido::ZenError do
      @agent.start!
    end

    assert_match(/already started/i, err.message)
  end

  test "#start! sets the start time for our stats funnel" do
    assert_changes "@collector.stats.started_at", from: nil do
      @agent.start!
    end
  end

  test "#start! warns if blocking mode is disabled" do
    @config.blocking_mode = false
    @agent.start!

    assert_logged :warn, /non-blocking mode enabled! no requests will be blocked/i
    refute_logged :info, /requests identified as attacks will be blocked/i
  end

  test "#start! notifies if blocking mode is enabled" do
    @config.blocking_mode = true
    @agent.start!

    refute_logged :warn, /non-blocking mode enabled! no requests will be blocked/i
    assert_logged :info, /requests identified as attacks will be blocked/i
  end

  test "#start! notifies if an API token has been set" do
    @config.api_token = "TOKEN"
    @agent.start!

    assert_logged :info, /api token set! reporting has been enabled/i
    refute_logged :warn, /no api token set! reporting has been disabled/i
  end

  test "#start! warns if there's no API token set" do
    @config.api_token = nil
    @agent.start!

    assert_logged :warn, /no api token set! reporting has been disabled/i
    refute_logged :debug, /api token set! reporting has been enabled/i
  end

  test "#start! reports a STARTED event" do
    @api_client.expect :report, {}, [Aikido::Zen::Events::Started]

    @agent.start!

    assert_mock @api_client
  end

  test "#start! takes the response of the STARTED event as runtime settings" do
    @api_client.expect :report,
      {"configUpdatedAt" => 1234567890},
      [Aikido::Zen::Events::Started]

    assert_changes -> { Aikido::Zen.runtime_settings.updated_at }, to: Time.at(1234567890) do
      @agent.start!
    end

    assert_mock @api_client
    assert_logged :info, /updated runtime settings/i
  end

  test "#start! logs an error if handling the STARTED event response raises" do
    @api_client.expect :report, {"configUpdatedAt" => 1234567890}, [Aikido::Zen::Events::Started]

    @agent.stub :update_settings_from_runtime_config!, ->(*) { raise "boom" } do
      assert_nothing_raised { @agent.start! }
    end

    assert_logged :error, /boom/
  end

  test "#start! does not report a STARTED event if it does not have an API token" do
    @config.api_token = nil

    def @api_client.report(event)
      raise "Should not report anything"
    end

    assert_nothing_raised do
      @agent.start!
    end
  end

  test "#start! logs an error if updating firewall lists on startup raises" do
    @agent.stub :update_settings_from_runtime_firewall_lists!, ->(*) { raise "boom" } do
      assert_nothing_raised { @agent.start! }
    end

    assert_logged :error, /boom/
  end

  test "#start! registers a handler for config-updated events when realtime settings updates are enabled" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(1000)

    @api_client.expect :fetch_runtime_firewall_lists, {}
    @api_client.expect :fetch_runtime_config, {"configUpdatedAt" => 2000}
    @api_client.expect :fetch_runtime_firewall_lists, {}

    @agent.start!

    handlers = @api_stream.instance_variable_get(:@handlers)

    handlers.each do |handler|
      handler.call(type: "config-updated", data: {"configUpdatedAt" => 2000})
    end

    assert_logged :debug, /received server-sent event: config-updated/i
    assert_logged :info, /updated runtime settings after server-sent event/i

    assert_mock @api_client
  end

  test "#start! does not register any event handlers when realtime settings updates are disabled" do
    @config.realtime_settings_updates_enabled = false

    @agent.start!

    assert_empty @api_stream.instance_variable_get(:@handlers)
  end

  test "#start! starts the api_stream when the runtime settings response enables realtime updates, even if the config flag is off" do
    @config.realtime_settings_updates_enabled = false

    @api_client.expect :report,
      {"configUpdatedAt" => 1234567890, "enabledFeatures" => ["realtime_updates"]},
      [Aikido::Zen::Events::Started]

    @agent.start!

    assert @api_stream.started?
    refute_empty @api_stream.instance_variable_get(:@handlers)

    assert_mock @api_client
  end

  test "#start! does not start the api_stream when neither the config flag nor the runtime settings enable realtime updates" do
    @config.realtime_settings_updates_enabled = false

    @api_client.expect :report,
      {"configUpdatedAt" => 1234567890, "enabledFeatures" => []},
      [Aikido::Zen::Events::Started]

    @agent.start!

    refute @api_stream.started?
    assert_empty @api_stream.instance_variable_get(:@handlers)

    assert_mock @api_client
  end

  test "#start! starts heartbeats and the api_stream even if the initial settings update reports no change" do
    assert_difference "@worker.jobs.size", +1 do
      @agent.stub :update_settings_from_runtime_config!, ->(*) { false } do
        @agent.start!
      end
    end

    assert @api_stream.started?
    refute_empty @api_stream.instance_variable_get(:@handlers)
  end

  test "#start! starts polling for setting updates every minute" do
    @api_client.expect :should_fetch_settings?, false

    assert_difference "@worker.jobs.size", +1 do
      @agent.start!
    end

    timer = @worker.jobs.first
    assert_equal @config.polling_interval, timer.execution_interval

    refute_logged :info, /updated runtime settings after polling/i

    assert_mock @api_client
  end

  test "#start! updates the runtime settings after polling if needed" do
    @api_client.expect :should_fetch_settings?, true
    @api_client.expect :fetch_runtime_config, {"configUpdatedAt" => 1234567890}

    assert_changes -> { Aikido::Zen.runtime_settings.updated_at }, to: Time.at(1234567890) do
      @agent.start!
    end

    assert_logged :info, /updated runtime settings after polling/i

    assert_mock @api_client
  end

  test "refreshes Sidequest on config-updated even when the regular config is unchanged" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(1000)
    snapshot = {"updatedAt" => 1, "enabled" => true, "sidequestIPs" => ["192.0.2.1"],
                "responseTimeoutMs" => 1000, "maxBodySizeBytes" => 4096, "maxInflightRequests" => 1}
    stub_request(:get, "#{@config.api_endpoint}/api/runtime/sidequest/config")
      .to_return(body: JSON.generate(snapshot))
      .then.to_return(body: JSON.generate(snapshot.merge("updatedAt" => 2, "sidequestIPs" => ["192.0.2.2"])))

    @agent.start!
    assert Aikido::Zen.sidequest.sidequest_ip?("192.0.2.1")

    @api_stream.instance_variable_get(:@handlers).each do |handler|
      handler.call(type: "config-updated", data: {"configUpdatedAt" => 1000})
    end

    refute Aikido::Zen.sidequest.sidequest_ip?("192.0.2.1")
    assert Aikido::Zen.sidequest.sidequest_ip?("192.0.2.2")
  end

  test "#handle_attack logs the attack's message" do
    attack = TestAttack.new(sink: @test_sink)

    @agent.handle_attack(attack)

    assert_logged :error,
      /Zen has detected a humanized test attack name: test\(\.\.\.\) originating from \.path\z/
  end

  test "#handle_attack does not log the client IP, payload, stack or user of the attack" do
    context = Aikido::Zen::Context.from_rack_env(Rack::MockRequest.env_for("/test", "REMOTE_ADDR" => "1.2.3.4"))
    context.request.actor = Aikido::Zen::Actor.new(id: "1", name: "Alice")

    @agent.handle_attack(TestAttack.new(sink: @test_sink, context: context))

    assert_logged :error,
      /Zen has detected a humanized test attack name: test\(\.\.\.\) originating from \.path\z/
  end

  test "#handle_attack does not let the path of the attack break the log line" do
    attack = TestAttack.new(sink: @test_sink)
    attack.define_singleton_method(:input) { Aikido::Zen::Payload.new("value", :query, "a\r\nb") }

    @agent.handle_attack(attack)

    assert_logged :error,
      /Zen has detected a humanized test attack name: test\(\.\.\.\) originating from query\.a  b\z/
  end

  test "#handle_attack reports an ATTACK event" do
    @api_client.expect :report, nil, [Aikido::Zen::Events::Attack]

    @agent.handle_attack(TestAttack.new(sink: @test_sink))

    assert_mock @api_client
  end

  test "#handle_attack reports the user of the request" do
    context = Aikido::Zen::Context.from_rack_env(Rack::MockRequest.env_for("/test"))
    context.request.actor = Aikido::Zen::Actor.new(id: "1", name: "Alice")

    @api_client.expect(:report, nil) do |event|
      assert_equal({"id" => "1", "name" => "Alice"}, event.as_json["attack"]["user"])
    end

    @agent.handle_attack(TestAttack.new(sink: @test_sink, context: context))

    assert_mock @api_client
  end

  test "#handle_attack does not report an event if the API can't make requests" do
    @config.api_token = nil

    @agent.stub :report, -> { raise "#report called unexpectedly" } do
      assert_nothing_raised do
        @agent.handle_attack(TestAttack.new(sink: @test_sink))
      end
    end
  end

  test "#handle_attack raises an error if blocking_mode is configured" do
    @config.blocking_mode = true

    attack = TestAttack.new(sink: @test_sink)

    assert_raises Aikido::Zen::UnderAttackError do
      @agent.handle_attack(attack)
    end
  end

  test "#handle_attack marks that the attack will be blocked before reporting the event" do
    @config.blocking_mode = true

    agent = Minitest::Mock.new(@agent)
    agent.expect :report, nil do |event|
      assert event.attack.blocked?
    end

    assert_raises Aikido::Zen::UnderAttackError do
      attack = TestAttack.new(sink: @test_sink)
      agent.handle_attack(attack)
    end
  end

  test "#handle_attack does not raise if blocking_mode is off" do
    @config.blocking_mode = false

    attack = TestAttack.new(sink: @test_sink)

    assert_nothing_raised do
      @agent.handle_attack(attack)
    end
  end

  test "#handle_attack does not mark that the attack was blocked if blocking_mode is off" do
    @config.blocking_mode = false

    agent = Minitest::Mock.new(@agent)
    agent.expect :report, nil do |event|
      refute event.attack.blocked?
    end

    assert_nothing_raised do
      attack = TestAttack.new(sink: @test_sink)
      agent.handle_attack(attack)
    end
  end

  test "#send_heartbeat reports a heartbeat event and updates the settings" do
    event = Aikido::Zen::Collector::Events::TrackRequest.new

    @collector.add_event(event)

    @api_client.expect :report, {"receivedAnyStats" => true} do |heartbeat|
      heartbeat.is_a?(Aikido::Zen::Events::Heartbeat)
    end

    assert_changes -> { Aikido::Zen.runtime_settings.received_any_stats }, to: true do
      @agent.send_heartbeat
    end

    assert_mock @api_client
  end

  test "#send_heartbeat flushes events when sending the heartbeat" do
    event = Aikido::Zen::Collector::Events::TrackRequest.new

    @collector.add_event(event)

    assert @collector.has_events?

    @agent.send_heartbeat

    refute @collector.has_events?
  end

  test "#send_heartbeat does nothing if we don't have an API token" do
    @config.api_token = nil

    @agent.stub :report, -> { raise "#report called unexpectedly" } do
      assert_nothing_raised do
        @agent.send_heartbeat
      end
    end
  end

  test "#send_heartbeat does not try to update stats if the API returns null" do
    event = Aikido::Zen::Collector::Events::TrackRequest.new

    # this happens e.g. when events are rate limited
    @api_client.expect :report, nil do |heartbeat|
      heartbeat.is_a?(Aikido::Zen::Events::Heartbeat)
    end

    @collector.add_event(event)

    assert_nothing_raised do
      @agent.send_heartbeat
    end

    refute_logged :info, /Updated runtime settings after heartbeat/

    assert_mock @api_client
  end

  test "#updated_settings! configures a timer for the configured frequency" do
    Aikido::Zen.runtime_settings.heartbeat_interval = 10

    assert_difference "@worker.jobs.size", +1 do
      @agent.updated_settings!
    end

    timer = @worker.jobs.first
    assert_equal 10, timer.execution_interval

    assert_logged :debug, /scheduling heartbeats every 10 seconds/i
  end

  test "#updated_settings! resets the timer if the interval changes" do
    settings = Aikido::Zen.runtime_settings
    settings.heartbeat_interval = 10
    assert_difference "@worker.jobs.size", +1 do
      @agent.updated_settings!
    end

    first_timer = @worker.jobs.last
    assert_equal 10, first_timer.execution_interval
    assert first_timer.running?

    settings.heartbeat_interval = 20
    assert_difference "@worker.jobs.size", +1 do
      @agent.updated_settings!
    end

    second_timer = @worker.jobs.last
    assert_equal 20, second_timer.execution_interval
    refute first_timer.running?
    assert second_timer.running?
  end

  test "#updated_settings! does not restart heartbeats when they are running and not stale" do
    Aikido::Zen.runtime_settings.heartbeat_interval = 10
    @agent.updated_settings!

    assert_no_difference "@worker.jobs.size" do
      @agent.updated_settings!
    end
  end

  test "#start! queues a one-off tasks for each initial heartbeat delay" do
    size = @config.initial_heartbeat_delays.size

    assert_difference "@worker.delayed.size", size do
      @agent.start!
    end

    tasks = @worker.delayed.last(size)

    size.times do |i|
      assert_equal @config.initial_heartbeat_delays[i], tasks[i].initial_delay
      assert tasks[i].pending? # is queued for execution
    end
  end

  test "#start! successfully sends the initial heartbeats" do
    # Make sure there are _some_ stats
    @collector.track_request

    # Ignore the actual delay
    def @worker.delay(*)
      yield
    end

    heartbeat_sent = false

    @agent.stub(:send_heartbeat, -> { heartbeat_sent = true }) do
      @agent.start!
    end

    assert heartbeat_sent
  end

  test "#updated_settings! does not queue a one-off task if the server received stats" do
    settings = Aikido::Zen.runtime_settings
    settings.received_any_stats = true

    assert_no_difference "@worker.delayed.size" do
      @agent.updated_settings!
    end

    assert_empty @worker.delayed
  end

  test "#report logs API errors" do
    event = Aikido::Zen::Event.new(type: "test")

    @api_client.expect :report, nil do |_|
      request = Net::HTTP::Post.new("/")
      response = OpenStruct.new(code: "400", message: "Bad request", body: "")

      raise Aikido::Zen::APIError.new(request, response)
    end

    assert_nothing_raised { @agent.report(event) }

    assert_logged :error, %r{Error in POST /: 400 Bad request}i

    assert_mock @api_client
  end

  test "#report logs network errors" do
    event = Aikido::Zen::Event.new(type: "test")

    @api_client.expect :report, nil do |_|
      request = Net::HTTP::Post.new("/")
      error = Net::ReadTimeout.new("test")
      raise Aikido::Zen::NetworkError.new(request, error)
    end

    assert_nothing_raised { @agent.report(event) }

    assert_logged :error, %r{Error in POST /: Net::ReadTimeout with "test"}i

    assert_mock @api_client
  end

  class TestAttack < Aikido::Zen::Attack
    def initialize(sink: nil, context: nil, operation: "test")
      super
    end

    def metadata
      {extra_metadata: "value"}
    end

    def humanized_name
      "humanized test attack name"
    end

    def kind
      "test_attack"
    end

    def input
      Aikido::Zen::Payload.new("value", "source", "path")
    end

    def exception(*)
      Aikido::Zen::UnderAttackError.new(self)
    end
  end

  test "#should_fetch_settings? returns false when the agent cannot make requests" do
    @config.api_token = nil

    refute @agent.send(:should_fetch_settings?, Time.now)
  end

  test "#should_fetch_settings? returns true when settings have never been fetched" do
    assert_nil Aikido::Zen.runtime_settings.updated_at

    assert @agent.send(:should_fetch_settings?, Time.now)
  end

  test "#should_fetch_settings? returns true when updated_at is newer than the last fetch" do
    Aikido::Zen.runtime_settings.updated_at = Time.now - 10

    assert @agent.send(:should_fetch_settings?, Time.now)
  end

  test "#should_fetch_settings? returns false when updated_at is not newer than the last fetch" do
    last = Time.now
    Aikido::Zen.runtime_settings.updated_at = last

    refute @agent.send(:should_fetch_settings?, last)
  end

  test "#settings_updated fetches and updates settings when the timestamp is newer" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(1000)

    @api_client.expect(:fetch_runtime_config, {"configUpdatedAt" => 2000})
    @api_client.expect(:fetch_runtime_firewall_lists, {})

    @agent.send(:settings_updated, {data: {"configUpdatedAt" => 2000}})

    assert_mock @api_client
    assert_logged :info, /updated runtime settings after server-sent event/i
    assert_logged :info, /updated runtime firewall list after server-sent event/i
  end

  test "#settings_updated does not fetch when the timestamp is not newer" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(2000)

    @agent.send(:settings_updated, {data: {"configUpdatedAt" => 1000}})

    refute_logged :info, /updated runtime settings after server-sent event/i
  end

  test "#settings_updated ignores newer events that arrive too fast" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(1000)

    @api_client.expect(:fetch_runtime_config, {"configUpdatedAt" => 2000})
    @api_client.expect(:fetch_runtime_firewall_lists, {})

    @agent.send(:settings_updated, {data: {"configUpdatedAt" => 2000}})
    @agent.send(:settings_updated, {data: {"configUpdatedAt" => 3000}})

    assert_mock @api_client
  end

  test "#settings_updated does not let a stale event suppress a genuine later update" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(2000)

    # A stale/duplicate event that doesn't trigger a fetch should not start the
    # "arrived too fast" cooldown, or it could suppress the next genuine update.
    @agent.send(:settings_updated, {data: {"configUpdatedAt" => 1000}})

    @api_client.expect(:fetch_runtime_config, {"configUpdatedAt" => 3000})
    @api_client.expect(:fetch_runtime_firewall_lists, {})

    @agent.send(:settings_updated, {data: {"configUpdatedAt" => 3000}})

    assert_mock @api_client
  end

  test "#update_settings_from_runtime_config! updates settings and logs a message including the reason" do
    config_data = {"configUpdatedAt" => 1234567890}

    assert @agent.send(:update_settings_from_runtime_config!, config_data, reason: "for some reason")

    assert_logged :info, /updated runtime settings for some reason/i
  end

  test "#update_settings_from_runtime_config! returns false and does not log when settings are unchanged" do
    config_data = {"configUpdatedAt" => 1234567890}
    Aikido::Zen.api_cache.update_runtime_config(config_data)

    refute @agent.send(:update_settings_from_runtime_config!, config_data, reason: "for some reason")

    refute_logged :info, /updated runtime settings/i
  end

  test "#update_settings_from_runtime_config! does not log when the config timestamp is unchanged" do
    Aikido::Zen.runtime_settings.updated_at = Time.at(1234567890)

    config_data = {"configUpdatedAt" => 1234567890, "blockedUserIds" => ["1"]}

    refute @agent.send(:update_settings_from_runtime_config!, config_data, reason: "for some reason")

    refute_logged :info, /updated runtime settings/i
  end

  test "#update_settings_from_runtime_firewall_lists! updates settings and logs a message including the reason" do
    firewall_data = {"blockedIPAddresses" => []}

    assert @agent.send(:update_settings_from_runtime_firewall_lists!, firewall_data, reason: "for some reason")

    assert_logged :info, /updated runtime firewall list for some reason/i
  end

  test "#update_settings_from_runtime_firewall_lists! returns false and does not log when settings are unchanged" do
    firewall_data = {"blockedIPAddresses" => []}
    Aikido::Zen.api_cache.update_runtime_firewall_lists(firewall_data)

    refute @agent.send(:update_settings_from_runtime_firewall_lists!, firewall_data, reason: "for some reason")

    refute_logged :info, /updated runtime firewall list/i
  end

  test "#update_settings_from_runtime_firewall_lists! does not log when the update did not change any settings" do
    firewall_data = {"blockedIPAddresses" => []}

    Aikido::Zen.firewall.stub :update_from_json, false do
      refute @agent.send(:update_settings_from_runtime_firewall_lists!, firewall_data, reason: "for some reason")
    end

    refute_logged :info, /updated runtime firewall list/i
  end

  class InvalidEncodingTest < ActiveSupport::TestCase
    setup do
      Aikido::Zen.config.blocking_mode = true

      @agent = Aikido::Zen::Agent.new
      @sink = Aikido::Zen::Sink.new("test", "test_op", scanners: [NOOP])
    end

    test "#handle_attack still raises when the attack has invalid UTF-8 bytes" do
      input = (+"\xFF1 OR 1=1--").force_encoding("UTF-8")

      attack = Aikido::Zen::Attacks::SQLInjectionAttack.new(
        query: "SELECT * FROM users WHERE token = #{input}",
        input: Aikido::Zen::Payload.new(input, :query, "token"),
        dialect: Aikido::Zen::SQL::Dialects.fetch(:mysql),
        failed_to_tokenize: false,
        context: nil,
        sink: @sink,
        operation: "test"
      )

      assert_raises Aikido::Zen::UnderAttackError do
        @agent.handle_attack(attack)
      end
    end
  end
end
