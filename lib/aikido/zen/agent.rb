# frozen_string_literal: true

require "concurrent"
require_relative "event"
require_relative "config"
require_relative "system_info"

module Aikido::Zen
  # Handles the background processes that communicate with the Aikido servers,
  # including managing the runtime settings that keep the app protected.
  class Agent
    # Initialize and start an agent instance.
    #
    # @return [Aikido::Zen::Agent]
    def self.start(**opts)
      new(**opts).tap(&:start!)
    end

    def initialize(
      config: Aikido::Zen.config,
      settings: Aikido::Zen.runtime_settings,
      collector: Aikido::Zen.collector,
      worker: Aikido::Zen::Worker.new(config: config),
      sidequest_worker: Aikido::Zen::Worker.new(config: config),
      api_client: Aikido::Zen::APIClient.new(config: config),
      api_stream: Aikido::Zen::APIStream.new(config: config)
    )
      @config = config
      @settings = settings
      @collector = collector
      @worker = worker
      @sidequest_worker = sidequest_worker
      @sidequest_refresh_pending = Concurrent::AtomicBoolean.new(false)
      @api_client = api_client
      @api_stream = api_stream

      @started_at = nil

      @runtime_config_update_mutex = Mutex.new
      @runtime_firewall_lists_update_mutex = Mutex.new
    end

    def started?
      !!@started_at
    end

    def start!
      @config.logger.info("Starting Aikido agent v#{Aikido::Zen::VERSION}")

      raise Aikido::ZenError, "Aikido Agent already started!" if started?
      @started_at = Time.now.utc
      @collector.start(at: @started_at)

      if Aikido::Zen.blocking_mode?
        @config.logger.info("Requests identified as attacks will be blocked")
      else
        @config.logger.warn("Non-blocking mode enabled! No requests will be blocked")
      end

      if @api_client.can_make_requests?
        @config.logger.info("API Token set! Reporting has been enabled")
      else
        @config.logger.warn("No API Token set! Reporting has been disabled")
        return
      end

      # Code coverage is disabled here because the block is only called when
      # the process exits.
      # :nocov:
      at_exit { stop! if started? }
      # :nocov:

      poll_for_sidequest_config

      report(Events::Started.new(time: @started_at)) do |response|
        update_settings_from_runtime_config!(response, reason: "after start")
        updated_settings!

        if @config.realtime_settings_updates_enabled? || @settings.realtime_settings_updates_enabled?
          @api_stream.handle("config-updated") do |event|
            @config.logger.debug("Received server-sent event: config-updated")
            refresh_sidequest_on_event
            settings_updated(event)
          end
          @api_stream.handle("sidequest-ips-changed") do |event|
            Aikido::Zen.sidequest.apply_ip_changes(event[:data])
          end

          @api_stream.start!
        end
      rescue => err
        @config.logger.error(err.message)
      end

      @worker.perform do
        update_settings_from_runtime_firewall_lists!(@api_client.fetch_runtime_firewall_lists, reason: "after start")
      rescue => err
        @config.logger.error(err.message)
      end

      poll_for_setting_updates

      @config.initial_heartbeat_delays.each do |heartbeat_delay|
        @worker.delay(heartbeat_delay) do
          send_heartbeat
          @config.logger.info("Executed initial heartbeat after #{heartbeat_delay} seconds")
        end
      end
    end

    # Clean up any ongoing threads, and reset the state. Called automatically
    # when the process exits.
    #
    # @return [void]
    def stop!
      @config.logger.info("Stopping Aikido agent")
      @started_at = nil
      @worker.shutdown

      @api_stream.stop!
      @sidequest_worker.shutdown
    end

    # Respond to the runtime settings changing after being fetched from the
    # Aikido servers.
    #
    # @return [void]
    def updated_settings!
      if !heartbeats.running?
        heartbeats.start { send_heartbeat }
      elsif heartbeats.stale_settings?
        heartbeats.restart { send_heartbeat }
      end
    end

    # Given an Attack, report it to the Aikido server, and/or block the request
    # depending on configuration.
    #
    # @param attack [Attack] a detected attack.
    # @return [void]
    #
    # @raise [Aikido::Zen::UnderAttackError] if the firewall is configured
    #   to block requests.
    def handle_attack(attack)
      attack.will_be_blocked! if Aikido::Zen.blocking_mode?

      # Recording the attack must never prevent us from blocking it.
      begin
        @config.logger.error(attack_log_message(attack))

        report(Events::Attack.new(attack: attack)) if @api_client.can_make_requests?

        @collector.track_attack(attack)
      rescue => err
        @config.logger.error("Zen failed to record an attack: #{err.class}: #{err.message}")
      end

      raise attack if attack.blocked?
    end

    # Asynchronously reports an Event of any kind to the Aikido dashboard. If
    # given a block, the API response will be passed to the block for handling.
    #
    # @param event [Aikido::Zen::Event]
    # @yieldparam response [Object] the response from the reporting API in case
    #   of a successful request.
    #
    # @return [void]
    def report(event)
      @worker.perform do
        response = @api_client.report(event)
        yield response if response && block_given?
      rescue Aikido::Zen::APIError, Aikido::Zen::NetworkError => err
        @config.logger.error(err.message)
      end
    end

    # Reports a custom event tracked via Aikido::Zen.track, if
    # reporting is enabled.
    #
    # @param event [Aikido::Zen::Events::Custom]
    # @return [void]
    def report_custom_event(event)
      report(event) if @api_client.can_make_requests?
    end

    # @api private
    #
    # Atomically flushes all the stats stored by the agent, and sends a
    # heartbeat event. Scheduled to run automatically on a recurring schedule
    # when reporting is enabled.
    #
    # @param at [Time] the event time. Defaults to now.
    # @return [void]
    # @see Aikido::Zen::RuntimeSettings#heartbeat_interval
    def send_heartbeat(at: Time.now.utc)
      return unless @api_client.can_make_requests?

      heartbeat = @collector.flush
      report(heartbeat) do |response|
        if update_settings_from_runtime_config!(response, reason: "after heartbeat")
          updated_settings!

          update_settings_from_runtime_firewall_lists!(@api_client.fetch_runtime_firewall_lists, reason: "after heartbeat")
        # :nocov:
        else
          # empty
        end
        # :nocov:
      end
    end

    # @api private
    #
    # Sets up the timer task that polls the Aikido Runtime API for updates to
    # the runtime settings every minute.
    #
    # @return [void]
    # @see Aikido::Zen::RuntimeSettings
    def poll_for_setting_updates
      @worker.every(@config.polling_interval, run_now: true) do
        if @api_client.should_fetch_settings?
          if update_settings_from_runtime_config!(@api_client.fetch_runtime_config, reason: "after polling")
            updated_settings!
          # :nocov:
          else
            # empty
          end
          # :nocov:

          update_settings_from_runtime_firewall_lists!(@api_client.fetch_runtime_firewall_lists, reason: "after polling")
        end
      end
    end

    private

    def poll_for_sidequest_config
      @sidequest_worker.every(60, run_now: true) { refresh_sidequest_config }
    end

    def refresh_sidequest_on_event
      return unless @sidequest_refresh_pending.make_true

      @sidequest_worker.perform do
        @sidequest_refresh_pending.make_false
        refresh_sidequest_config
      end
    end

    def refresh_sidequest_config
      @sidequest_client ||= Sidequest::Client.new(config: @config)
      Aikido::Zen.sidequest.apply_config(@sidequest_client.fetch_config)
    end

    def attack_log_message(attack)
      input = attack.as_json

      format(
        "Zen has %s a %s: %s(...) originating from %s%s",
        attack.blocked? ? "blocked" : "detected",
        attack.humanized_name,
        attack.operation,
        input["source"],
        # The path is built from names in the request, so it can't be trusted
        # not to split the log line.
        input["path"].to_s.gsub(/[\r\n]/, " ")
      )
    end

    def settings_updated(event)
      updated_at = Time.at(event[:data]["configUpdatedAt"].to_i)

      if should_fetch_settings?(updated_at)
        return if realtime_settings_updates_too_fast?

        if update_settings_from_runtime_config!(@api_client.fetch_runtime_config, reason: "after server-sent event")
          updated_settings!

          update_settings_from_runtime_firewall_lists!(@api_client.fetch_runtime_firewall_lists, reason: "after server-sent event")
        # :nocov:
        else
          # empty
        end
        # :nocov:
      end
    end

    def should_fetch_settings?(updated_at, last_updated_at = Aikido::Zen.runtime_settings.updated_at)
      return false unless @api_client.can_make_requests?
      return true if last_updated_at.nil?

      updated_at > last_updated_at
    end

    def realtime_settings_updates_too_fast?
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

      last_updated_at = @realtime_settings_updates_last_updated_at
      if last_updated_at && now - last_updated_at < @config.realtime_settings_updates_min_time_between_events
        return true
      end

      @realtime_settings_updates_last_updated_at = now

      false
    end

    def heartbeats
      @heartbeats ||= Aikido::Zen::Agent::HeartbeatsManager.new(
        config: @config,
        worker: @worker
      )
    end

    # @param data [Hash]
    # @param reason [String] context appended to the log message when logged
    # @return [Boolean] whether the settings were updated; or nil if another
    #   thread is already applying an update.
    def update_settings_from_runtime_config!(data, reason:)
      # :nocov:
      return unless @runtime_config_update_mutex.try_lock
      # :nocov:
      begin
        return false unless Aikido::Zen.api_cache.update_runtime_config(data)

        if Aikido::Zen.runtime_settings.update_from_json(data)
          @config.logger.info("Updated runtime settings #{reason}")
          true
        else
          false
        end
      ensure
        @runtime_config_update_mutex.unlock
      end
    end

    # @param data [Hash]
    # @param reason [String] context appended to the log message when logged
    # @return [Boolean] whether the settings were updated; or nil if another
    #   thread is already applying an update.
    def update_settings_from_runtime_firewall_lists!(data, reason:)
      # :nocov:
      return unless @runtime_firewall_lists_update_mutex.try_lock
      # :nocov:
      begin
        return false unless Aikido::Zen.api_cache.update_runtime_firewall_lists(data)

        if Aikido::Zen.firewall.update_from_json(data)
          @config.logger.info("Updated runtime firewall list #{reason}")
          true
        else
          false
        end
      ensure
        @runtime_firewall_lists_update_mutex.unlock
      end
    end
  end
end

require_relative "agent/heartbeats_manager"
