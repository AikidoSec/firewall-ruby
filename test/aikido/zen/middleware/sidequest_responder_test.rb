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

  test "uses the raw target even when the app path was normalized, and includes an already set user" do
    lookup = stub_fetch_decoy(DECOY, method: "GET", path: "/mounted/a//b%2f/", user_id: "user-1")
    responder = Aikido::Zen::Middleware::SidequestResponder.new(->(_) { flunk "app handled the decoy" })
    app = Aikido::Zen::Middleware::ContextSetter.new(->(env) do
      Aikido::Zen.set_user(id: "user-1")
      responder.call(env)
    end)

    env = Rack::MockRequest.env_for("/a/b%2F", "REMOTE_ADDR" => IP,
      "SCRIPT_NAME" => "/mounted", "REQUEST_URI" => "/mounted/a//b%2f/?not=sent")
    assert_equal [200, {"content-type" => "text/plain", "cache-control" => "no-store", "content-length" => "5"}, ["decoy"]], app.call(env)
    assert_requested lookup, times: 1
  end

  test "falls through when outbound blocking stops fetching the decoy" do
    Aikido::Zen.runtime_settings.block_new_outbound = true
    fetch_decoy = stub_fetch_decoy(DECOY, method: "GET")

    assert_equal [201, {}, [""]], @app.call(Rack::MockRequest.env_for("/form", "REMOTE_ADDR" => IP, "REQUEST_URI" => "/form"))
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

    env = form_env("answer=42")
    env["CONTENT_TYPE"] = "Application/X-WWW-Form-Urlencoded; charset=utf-8"
    status, _headers, body = @app.call(env)

    assert_equal [200, ["decoy"]], [status, body]
  end

  test "does not hand malformed decoys to Rack" do
    [DECOY.except("status"), DECOY.merge("bodyBase64" => "%%%"),
      DECOY.merge("headers" => {"retry-after" => 123})].each_with_index do |decoy, index|
      path = "/malformed-#{index}"
      lookup = stub_fetch_decoy(decoy, path: path)
      assert_equal [201, {}, ["answer=42"]], @app.call(form_env("answer=42", path: path))
      assert_requested lookup, times: 1
    end

    lookup = stub_fetch_decoy(FORM)
    submit = stub_request(:post, SUBMIT_URL).to_return(body: JSON.generate(DECOY.merge("status" => "200")))
    assert_equal [201, {}, ["answer=42"]], @app.call(form_env("answer=42"))
    assert_requested lookup, times: 1
    assert_requested submit, times: 1
  end

  test "forwards only allowed decoy headers and sets framing and caching locally" do
    stub_fetch_decoy(DECOY.merge("headers" => {"Transfer-Encoding" => "chunked", "Set-Cookie" => "example=1",
                                               "Content-Length" => "99", "Cache-Control" => "public", "Retry-After" => "15"}))
    assert_equal [200, {"cache-control" => "no-store", "content-length" => "5", "retry-after" => "15"}, ["decoy"]], @app.call(form_env(""))
  end

  test "submits only literal allowlisted JSON scalars" do
    stub_fetch_decoy(FORM.merge("bodyFields" => %w[a.b yes count fraction unsafe overflow null nested]))
    submit = stub_request(:post, SUBMIT_URL).with(body: {"ipAddress" => IP, "continuationId" => "form-1",
                                                         "bodyFields" => {"a.b" => "literal", "yes" => true, "count" => 42, "fraction" => 1.25}}).to_return(status: 204)
    payload = '{"a.b":"literal","yes":true,"count":42,"fraction":1.25,"unsafe":9007199254740992,"overflow":1e999,"null":null,"nested":{},"private":1}'
    env = form_env(payload)
    env["CONTENT_TYPE"] = "application/json; charset=utf-8"
    Aikido::Zen.sidequest.apply_config(Aikido::Zen.sidequest.config_if_newer(nil).merge("updatedAt" => 2, "maxBodySizeBytes" => 256))

    assert_equal [201, {}, [payload]], @app.call(env)
    assert_requested submit, times: 1
  end

  test "falls through without submitting ambiguous or malformed forms" do
    lookup = stub_fetch_decoy(FORM)
    submit = stub_request(:post, SUBMIT_URL)
    ["answer=one&%61nswer=two", "answer=%ZZ"].each do |payload|
      assert_equal [201, {}, [payload]], @app.call(form_env(payload))
    end
    assert_requested lookup, times: 2
    assert_not_requested submit
  end

  test "falls through at the deadline but keeps the slot until the HTTP worker exits" do
    started = Queue.new
    canceled = Queue.new
    reading = Queue.new
    cleanup = Queue.new
    lookup = stub_request(:post, "https://sidequest.example/api/runtime/sidequest/response")
      .to_return do
        begin
          started << Thread.current
          reading.pop
        ensure
          canceled << true
          cleanup.pop
        end
        {status: 204}
      end
    request = -> { @app.call(Rack::MockRequest.env_for("/slow", "REMOTE_ADDR" => IP, "REQUEST_URI" => "/slow")) }

    rack_thread = Thread.new(&request)
    worker = Timeout.timeout(2) { started.pop }
    assert rack_thread.join(2), "Rack waited for the HTTP worker to exit"
    assert_equal [201, {}, [""]], rack_thread.value
    Timeout.timeout(2) { canceled.pop }
    assert worker.alive?

    assert_equal [201, {}, [""]], request.call
    assert_requested lookup, times: 1

    cleanup << true
    assert worker.join(2), "HTTP worker did not exit"
    stub_fetch_decoy(DECOY, method: "GET", path: "/slow")
    assert_equal 200, request.call.first
  ensure
    cleanup&.close
    reading&.close
    rack_thread&.join(2)
    worker&.join(2)
  end

  test "does not submit form bodies over the size limit" do
    stub_fetch_decoy(FORM)
    submit = stub_request(:post, SUBMIT_URL)
    payload = "answer=#{"x" * 80}"

    assert_equal [201, {}, [payload]], @app.call(form_env(payload))
    assert_not_requested submit
  end

  test "does not submit bodies with a different media type that shares the form prefix" do
    stub_fetch_decoy(FORM)
    submit = stub_request(:post, SUBMIT_URL)
    payload = "answer=42"
    env = form_env(payload)
    env["CONTENT_TYPE"] = "application/x-www-form-urlencoded-extra"

    assert_equal [201, {}, [payload]], @app.call(env)
    assert_not_requested submit
  end

  private

  def form_env(payload, path: "/form")
    Rack::MockRequest.env_for(path, "REMOTE_ADDR" => IP, "REQUEST_URI" => path,
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      :method => "POST", :input => payload)
  end

  def stub_fetch_decoy(data, method: "POST", path: "/form", user_id: nil)
    payload = {"ipAddress" => IP, "method" => method, "path" => path}
    payload["userId"] = user_id if user_id
    stub_request(:post, "https://sidequest.example/api/runtime/sidequest/response")
      .with(body: payload, headers: {"Authorization" => "test-token"})
      .to_return(body: JSON.generate(data))
  end
end
