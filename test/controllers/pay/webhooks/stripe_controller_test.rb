require "test_helper"

class Pay::Webhooks::StripeControllerTest < EngineIntegrationTest
  test "should handle stripe post requests" do
    post webhooks_stripe_path
    assert_response :bad_request
  end

  test "should parse a stripe webhook" do
    params = stripe_params(livemode: true)
    stripe_event = create_stripe_event(params)

    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(stripe_event.data.object)

    pay_customer = pay_customers(:stripe)
    pay_customer.update(processor_id: stripe_event.data.object.customer)

    assert_difference "Pay::Webhook.count" do
      assert_enqueued_with(job: Pay::Webhooks::ProcessJob) do
        post webhooks_stripe_path, params: params
        assert_response :success
      end
    end

    assert_difference "Pay::Charge.count" do
      perform_enqueued_jobs
    end
  end

  test "a failed enqueue returns 503 and a redelivery queues the event once" do
    params = stripe_params(livemode: true)
    create_stripe_event(params)
    adapter = Pay::Webhooks::ProcessJob.queue_adapter
    adapter.expects(:enqueue).raises(ActiveJob::EnqueueError.new("Unavailable"))

    assert_no_difference "Pay::Webhook.count" do
      post webhooks_stripe_path, params: params
      assert_response :service_unavailable
    end

    adapter.unstub(:enqueue)
    create_stripe_event(params)
    assert_difference "Pay::Webhook.count", 1 do
      post webhooks_stripe_path, params: params
      assert_response :ok
    end
    assert_enqueued_jobs 1, only: Pay::Webhooks::ProcessJob
  end

  test "acknowledges and skips events with no listener" do
    params = stripe_params(livemode: true).merge("type" => "unhandled.event")
    create_stripe_event(params)

    assert_no_difference "Pay::Webhook.count" do
      assert_no_enqueued_jobs do
        post webhooks_stripe_path, params: params
        assert_response :ok
      end
    end
  end

  test "should not enqueue a job for a test event if webhook_receive_test_events is false" do
    with_env("STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS" => "false") do
      params = stripe_params(livemode: false)
      create_stripe_event(params)

      assert_no_difference "Pay::Webhook.count" do
        post webhooks_stripe_path, params: params
        assert_response :success
      end
    end
  end

  test "should enqueue a job for a test event if webhook_receive_test_events is true" do
    with_env("STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS" => "true") do
      params = stripe_params(livemode: false)
      create_stripe_event(params)

      assert_difference "Pay::Webhook.count" do
        post webhooks_stripe_path, params: params
        assert_response :success
      end
    end
  end

  private

  def stripe_params(livemode:)
    {
      "id" => "evt_3JMPQbQK2ZHS99Rk0zZhIl7y",
      "object" => "event",
      "api_version" => "2020-08-27",
      "created" => 1628480731,
      "data" => json_fixture("stripe/charge.succeeded"),
      "livemode" => livemode,
      "pending_webhooks" => 3,
      "request" => {
        "id" => nil,
        "idempotency_key" => "in_1JMOTyQK2ZHS99Rk3k06zB02-initial_attempt-0dee959767cdedcc1"
      },
      "type" => "charge.succeeded"
    }
  end

  def create_stripe_event(params)
    stripe_event = ::Stripe::Event.construct_from(params)
    Pay::Webhooks::StripeController.any_instance.expects(:verified_event).returns(stripe_event)
    stripe_event
  end
end
