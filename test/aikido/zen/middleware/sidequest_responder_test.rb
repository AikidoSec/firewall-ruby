# frozen_string_literal: true

require "test_helper"

class Aikido::Zen::Middleware::SidequestResponderTest < ActiveSupport::TestCase
  IP = "192.0.2.1"
  DECOY = {"kind" => "decoy", "status" => 200, "headers" => {"Content-Type" => "text/plain"}, "bodyBase64" => "ZGVjb3k="}.freeze
  FORM = {"kind" => "form", "continuationId" => "form-1", "bodyFields" => ["answer", "challenge"]}.freeze
  SUBMIT_URL = "https://sidequest.example/api/runtime/sidequest/submit"

  setup do
    Aikido::Zen.config.api_token = "test-token"
    Aikido::Zen.config.api_endpoint = "https://sidequest.example"
    Aikido::Zen.sidequest.apply_config(
      "updatedAt" => 1,
      "enabled" => true,
      "sidequestIPs" => [IP],
      "responseTimeoutMs" => 1000,
      "maxBodySizeBytes" => 80,
      "maxInflightRequests" => 1
    )

    app = ->(env) { [201, {}, [env["rack.input"]&.read.to_s]] }
    responder = Aikido::Zen::Middleware::SidequestResponder.new(app)
    @app = Aikido::Zen::Middleware::ContextSetter.new(responder)
  end

  test "serves the decoy and fetches it for the raw path without the query string" do
    fetch_decoy = stub_fetch_decoy(DECOY, method: "GET", path: "/test%2Fdecoy")

    response = @app.call(Rack::MockRequest.env_for("/test%2Fdecoy?not=sent", "REMOTE_ADDR" => IP, "REQUEST_URI" => "/test%2Fdecoy?not=sent"))

    assert_equal [200, {"content-type" => "text/plain", "cache-control" => "no-store", "content-length" => "5"}, ["decoy"]], response
    assert_requested fetch_decoy, times: 1
  end

  test "falls through when outbound blocking stops fetching the decoy" do
    Aikido::Zen.runtime_settings.block_new_outbound = true
    fetch_decoy = stub_fetch_decoy(DECOY, method: "GET")

    assert_equal [201, {}, [""]], @app.call(Rack::MockRequest.env_for("/form", "REMOTE_ADDR" => IP))
    assert_not_requested fetch_decoy
  end

  test "submits only the requested form fields, reading the body from the start and restoring its position" do
    stub_fetch_decoy(FORM)
    submit = stub_request(:post, SUBMIT_URL)
      .with(body: {"ipAddress" => IP, "continuationId" => "form-1", "bodyFields" => {"answer" => "hello world", "challenge" => "wrong"}})
      .to_return(status: 204)
    payload = "answer=hello+world&challenge=wrong&extra=private"

    [0, payload.bytesize].each do |position|
      env = form_env(payload)
      env["rack.input"].seek(position)
      assert_equal [201, {}, [payload.byteslice(position..)]], @app.call(env)
    end
    assert_requested submit, times: 2
  end

  test "serves the decoy returned for a form submission" do
    stub_fetch_decoy(FORM)
    stub_request(:post, SUBMIT_URL).to_return(body: JSON.generate(DECOY))

    status, _headers, body = @app.call(form_env("answer=42"))

    assert_equal [200, ["decoy"]], [status, body]
  end

  test "does not submit form bodies over the size limit" do
    stub_fetch_decoy(FORM)
    submit = stub_request(:post, SUBMIT_URL)
    payload = "answer=#{"x" * 80}"

    assert_equal [201, {}, [payload]], @app.call(form_env(payload))
    assert_not_requested submit
  end

  private

  def form_env(payload)
    Rack::MockRequest.env_for("/form", "REMOTE_ADDR" => IP,
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      :method => "POST", :input => payload)
  end

  def stub_fetch_decoy(data, method: "POST", path: "/form")
    stub_request(:post, "https://sidequest.example/api/runtime/sidequest/response")
      .with(body: {"ipAddress" => IP, "method" => method, "path" => path}, headers: {"Authorization" => "test-token"})
      .to_return(body: JSON.generate(data))
  end
end
