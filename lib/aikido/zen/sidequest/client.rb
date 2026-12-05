# frozen_string_literal: true

require "net/http"

module Aikido::Zen
  class Sidequest::Client
    CONFIG_TIMEOUT = 3

    def initialize(config: Aikido::Zen.config, system_info: Aikido::Zen.system_info)
      @config = config
      @system_info = system_info
    end

    def fetch_config
      request(Net::HTTP::Get.new("/api/runtime/sidequest/config", headers), CONFIG_TIMEOUT)
    end

    def fetch_decoy(decoy_request, timeout:)
      post("response", decoy_request, timeout)
    end

    def submit_form(submission, timeout:)
      post("submit", submission, timeout)
    end

    private

    def post(route, payload, timeout)
      return unless timeout.positive?

      req = Net::HTTP::Post.new("/api/runtime/sidequest/#{route}", headers)
      req.content_type = "application/json"
      req.body = @config.json_encoder.call(payload)

      # A new thread has no request context, so Zen's HTTP sinks won't scan and rewind the body.
      thread = Thread.new { request(req, timeout) }
      thread.value if thread.join(timeout)
    end

    def request(req, timeout)
      url = @config.api_endpoint
      Net::HTTP.start(
        url.host, url.port,
        use_ssl: url.scheme == "https", max_retries: 0,
        open_timeout: timeout, read_timeout: timeout, write_timeout: timeout
      ) do |http|
        response = http.request(req)
        @config.json_decoder.call(response.body) if response.is_a?(Net::HTTPOK)
      end
    rescue
      nil
    end

    def headers
      @headers ||= {
        "Authorization" => @config.api_token,
        "Accept" => "application/json",
        "User-Agent" => "#{@system_info.library_name} v#{@system_info.library_version}"
      }.merge(@system_info.agent_headers)
    end
  end
end
