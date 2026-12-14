# frozen_string_literal: true

require "test_helper"

class Aikido::Zen::SidequestTest < ActiveSupport::TestCase
  IP = "192.0.2.1"
  OTHER_IP = "2001:db8::1"
  CONFIG = {
    "updatedAt" => 1, "enabled" => true, "sidequestIPs" => [IP],
    "responseTimeoutMs" => 1500, "maxBodySizeBytes" => 64 * 1024, "maxInflightRequests" => 1
  }.freeze

  setup { @sidequest = Aikido::Zen::Sidequest.new }

  test "a newer config replaces the IP list and an older one is ignored" do
    @sidequest.apply_config(CONFIG.merge("updatedAt" => 2, "sidequestIPs" => [OTHER_IP]))
    @sidequest.apply_config(CONFIG)
    refute @sidequest.sidequest_ip?(IP)
    assert @sidequest.sidequest_ip?(OTHER_IP)

    @sidequest.apply_config(CONFIG.merge("updatedAt" => 3, "enabled" => false))
    refute @sidequest.sidequest_ip?(OTHER_IP)
  end

  test "IP changes apply on top of the config, unless they are older" do
    @sidequest.apply_config(CONFIG.merge("updatedAt" => 2))
    @sidequest.apply_ip_changes("updatedAt" => 3, "added" => [OTHER_IP], "removed" => [IP])
    @sidequest.apply_ip_changes("updatedAt" => 2, "added" => [IP], "removed" => [])

    refute @sidequest.sidequest_ip?(IP)
    assert @sidequest.sidequest_ip?(OTHER_IP)
  end

  test "matches IPv4-mapped and uncompressed IPv6 client addresses" do
    @sidequest.apply_config(CONFIG.merge("sidequestIPs" => [IP, OTHER_IP]))

    assert @sidequest.sidequest_ip?("::ffff:#{IP}")
    assert @sidequest.sidequest_ip?("2001:DB8:0:0:0:0:0:1")
  end

  test "uses the configured response timeout and body size" do
    @sidequest.apply_config(CONFIG)

    assert_equal 1_500, @sidequest.settings.response_timeout_ms
    assert_equal 64 * 1024, @sidequest.settings.max_body_size_bytes
  end

  test "rejects invalid snapshots and deltas without advancing the timestamp" do
    @sidequest.apply_config(CONFIG.merge("sidequestIPs" => ["::ffff:#{IP}"]))
    assert @sidequest.sidequest_ip?(IP)

    [{"responseTimeoutMs" => nil}, {"maxBodySizeBytes" => 0}, {"maxInflightRequests" => "1"},
      {"enabled" => "false"}, {"sidequestIPs" => ["192.0.2.1/24"]}].each do |invalid|
      @sidequest.apply_config(CONFIG.merge("updatedAt" => 3).merge(invalid))
      assert_equal 1, @sidequest.updated_at
    end

    @sidequest.apply_ip_changes("updatedAt" => 3, "added" => [IP], "removed" => ["::ffff:#{IP}"])
    @sidequest.apply_ip_changes("updatedAt" => 3, "added" => ["fe80::1%eth0"], "removed" => [])
    assert_equal 1, @sidequest.updated_at

    @sidequest.apply_ip_changes("updatedAt" => 2, "added" => ["2001:0DB8:0:0:0:0:0:1"], "removed" => ["::ffff:#{IP}"])
    refute @sidequest.sidequest_ip?(IP)
    assert @sidequest.sidequest_ip?(OTHER_IP)
  end

  test "rejects requests over the in-flight limit and frees the slot when fetching a decoy fails" do
    @sidequest.apply_config(CONFIG)

    assert_raises(IOError) do
      @sidequest.within_inflight_limit do
        assert_nil @sidequest.within_inflight_limit { true }
        raise IOError, "fetching decoy failed"
      end
    end

    assert @sidequest.within_inflight_limit { true }
  end
end
