# frozen_string_literal: true

require "net/http"
require "timeout"

module Aikido::Zen
  class Sidequest::Client
    CONFIG_TIMEOUT = 10

    def initialize(config: Aikido::Zen.config, system_info: Aikido::Zen.system_info)
      @config = config
      @system_info = system_info
    end

    def fetch_config
      Timeout.timeout(CONFIG_TIMEOUT) do
        request(Net::HTTP::Get.new("/api/runtime/sidequest/config", headers), CONFIG_TIMEOUT)
      end
    rescue Timeout::Error
      nil
    end

    def fetch_decoy(decoy_request, timeout:)
      post("response", decoy_request, timeout)
    end

    def submit_form(submission, timeout:)
      post("submit", submission, timeout)
    end

    private

    def post(route, payload, timeout)
      req = Net::HTTP::Post.new("/api/runtime/sidequest/#{route}", headers)
      req.content_type = "application/json"
      req.body = @config.json_encoder.call(payload)
      request(req, timeout)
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
