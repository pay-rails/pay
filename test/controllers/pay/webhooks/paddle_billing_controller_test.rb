require "test_helper"

class Pay::Webhooks::PaddleBillingControllerTest < EngineIntegrationTest
  test "should handle post requests" do
    post webhooks_paddle_billing_path
    assert_response :bad_request
  end

  test "should parse a paddle billing webhook" do
    Pay::Webhooks::PaddleBillingController.any_instance.expects(:valid_signature?).returns(true)

    assert_difference("Pay::Webhook.count") do
      assert_enqueued_with(job: Pay::Webhooks::ProcessJob) do
        post webhooks_paddle_billing_path, params: json_fixture("paddle_billing/subscription.created"), as: :json
        assert_response :success
      end
    end

    assert_difference -> { pay_customers(:paddle_billing).subscriptions.count } do
      perform_enqueued_jobs
    end
  end

  test "responds bad request to a signature header without parts" do
    post webhooks_paddle_billing_path, params: json_fixture("paddle_billing/subscription.created"), headers: {"Paddle-Signature" => "garbage"}
    assert_response :bad_request
  end

  test "responds bad request to a signature header with an empty hash" do
    post webhooks_paddle_billing_path, params: json_fixture("paddle_billing/subscription.created"), headers: {"Paddle-Signature" => "ts=1;h1="}
    assert_response :bad_request
  end

  test "accepts a request signed with the signing secret" do
    Pay::PaddleBilling.stubs(:signing_secret).returns("paddle_secret")
    body = {event_type: "subscription.created"}.to_json
    h1 = OpenSSL::HMAC.hexdigest("sha256", "paddle_secret", "1:#{body}")

    post webhooks_paddle_billing_path, params: body, headers: {"Content-Type" => "application/json", "Paddle-Signature" => "ts=1;h1=#{h1}"}
    assert_response :success
  end

  test "reads the event from the signed body, not a query string sent alongside it" do
    Pay::PaddleBilling.stubs(:signing_secret).returns("paddle_secret")
    body = {event_type: "customer.updated", data: {id: "ctm_123"}}.to_json
    h1 = OpenSSL::HMAC.hexdigest("sha256", "paddle_secret", "1:#{body}")
    forged = {event_type: "subscription.activated", data: {id: "sub_forged"}}

    assert_no_difference("Pay::Webhook.count") do
      post "#{webhooks_paddle_billing_path}?#{forged.to_query}", params: body, headers: {"Content-Type" => "text/plain", "Paddle-Signature" => "ts=1;h1=#{h1}"}
    end
    assert_response :success
  end

  test "rejects a signature whose timestamp carries the start of the signed body" do
    Pay::PaddleBilling.stubs(:signing_secret).returns("paddle_secret")
    body = {event_id: "evt_1", event_type: "subscription.created"}.to_json
    h1 = OpenSSL::HMAC.hexdigest("sha256", "paddle_secret", "1:#{body}")
    prefix, rest = body.split(":", 2)

    post webhooks_paddle_billing_path, params: rest, headers: {"Content-Type" => "text/plain", "Paddle-Signature" => "ts=1:#{prefix};h1=#{h1}"}
    assert_response :bad_request
  end

  test "rejects a request signed with an empty key when no signing secret is configured" do
    Pay::PaddleBilling.stubs(:signing_secret).returns(nil)
    body = {event_type: "subscription.created"}.to_json
    h1 = OpenSSL::HMAC.hexdigest("sha256", "", "1:#{body}")

    assert_no_difference("Pay::Webhook.count") do
      post webhooks_paddle_billing_path, params: body, headers: {"Content-Type" => "application/json", "Paddle-Signature" => "ts=1;h1=#{h1}"}
    end
    assert_response :bad_request
  end

  test "rejects a request signed with an empty key when the signing secret is blank" do
    Pay::PaddleBilling.stubs(:signing_secret).returns("")
    body = {event_type: "subscription.created"}.to_json
    h1 = OpenSSL::HMAC.hexdigest("sha256", "", "1:#{body}")

    post webhooks_paddle_billing_path, params: body, headers: {"Content-Type" => "application/json", "Paddle-Signature" => "ts=1;h1=#{h1}"}
    assert_response :bad_request
  end
end
