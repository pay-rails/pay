require "test_helper"

class Pay::Stripe::ProcessorTest < ActiveSupport::TestCase
  test "finds API keys from env" do
    with_env("STRIPE_PUBLIC_KEY" => "public", "STRIPE_PRIVATE_KEY" => "private", "STRIPE_SIGNING_SECRET" => "secret", "STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS" => "false") do
      assert_equal "public", Pay::Stripe.public_key
      assert_equal "private", Pay::Stripe.private_key
      assert_equal "secret", Pay::Stripe.signing_secret
      assert_equal false, Pay::Stripe.webhook_receive_test_events
    end
  end

  test "setup uses Pay's configured API key when Stripe is not configured" do
    original_api_key = ::Stripe.api_key
    ::Stripe.api_key = nil
    Pay::Stripe.stubs(:private_key).returns("configured")

    Pay::Stripe.setup

    assert_equal "configured", ::Stripe.api_key
  ensure
    ::Stripe.api_key = original_api_key
  end

  test "setup preserves an existing Stripe API key" do
    original_api_key = ::Stripe.api_key
    ::Stripe.api_key = "existing"
    Pay::Stripe.stubs(:private_key).returns("configured")

    Pay::Stripe.setup

    assert_equal "existing", ::Stripe.api_key
  ensure
    ::Stripe.api_key = original_api_key
  end

  test "setup leaves stripe_context unset with regular account keys" do
    with_env("STRIPE_CONTEXT" => nil) do
      ::Stripe.config.stripe_context = nil

      Pay::Stripe.setup
      assert_nil ::Stripe.config.stripe_context
    end
  end

  test "setup applies the context credential for Stripe Organizations API keys" do
    with_env("STRIPE_CONTEXT" => "acct_123") do
      Pay::Stripe.setup
      assert_equal "acct_123", ::Stripe.config.stripe_context.to_s
    end
  ensure
    ::Stripe.config.stripe_context = nil
  end

  test "webhook_receive_test_events default to true" do
    with_env("STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS" => nil) do
      assert_equal true, Pay::Stripe.webhook_receive_test_events
    end
  end

  test "webhook_receive_test_events respects boolean false in Rails credentials" do
    with_env("STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS" => nil) do
      Pay::Stripe.stubs(:credentials).returns(test: {stripe: {webhook_receive_test_events: false}}, stripe: {webhook_receive_test_events: true})
      assert_equal false, Pay::Stripe.webhook_receive_test_events
    end
  end

  test "env does not read Rails credentials when ENV var is set" do
    with_env("STRIPE_PRIVATE_KEY" => "sk_from_env") do
      Pay::Stripe.expects(:credentials).never
      assert_equal "sk_from_env", Pay::Stripe.private_key
    end
  end

  test "can generate a client_reference_id for a model" do
    user = users(:none)
    assert_equal "User_#{user.id}", Pay::Stripe.to_client_reference_id(user)
  end

  test "raises an error for client_reference_id if the object does not use Pay" do
    assert_raises ArgumentError do
      Pay::Stripe.to_client_reference_id("not-a-user-instance")
    end
  end

  test "can find a record by client_reference_id" do
    user = users(:none)
    assert_equal user, Pay::Stripe.find_by_client_reference_id("User_#{user.id}")
  end

  test "returns nil if record not found by client_reference_id" do
    assert_nil Pay::Stripe.find_by_client_reference_id("User_9999")
  end

  test "returns nil if client_reference_id is not an allowed class" do
    assert_nil Pay::Stripe.find_by_client_reference_id("Secret::Agent::Man_9999")
  end

  test "env ignores Stripe credentials when not defined" do
    Rails.stubs(:application).returns(nil)
    assert_nil Pay::Stripe.send(:credentials)
  end

  test "sync_checkout_session retries with an increasing delay" do
    session = ::Stripe::Checkout::Session.construct_from(id: "cs_1", object: "checkout.session", mode: "subscription", subscription: "sub_1")
    error = ::Stripe::InvalidRequestError.new("No such subscription", "subscription")
    ::Stripe::Checkout::SessionService.any_instance.stubs(:retrieve).raises(error).then.raises(error).then.returns(session)
    Pay::Stripe::Subscription.expects(:sync).with("sub_1", stripe_account: nil, customer: nil).returns(:synced)

    delays = sequence("delays")
    Pay::Stripe.expects(:sleep).with(0.15).in_sequence(delays)
    Pay::Stripe.expects(:sleep).with(0.3).in_sequence(delays)

    assert_equal :synced, Pay::Stripe.sync_checkout_session("cs_1")
  end

  test "sync_checkout_session retries when Subscription.sync wraps an InvalidRequestError" do
    session = ::Stripe::Checkout::Session.construct_from(id: "cs_1", object: "checkout.session", mode: "subscription", subscription: "sub_1", customer: "cus_1234")
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).once.returns(session)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve)
      .raises(::Stripe::InvalidRequestError.new("No such subscription", "subscription"))
      .then.returns(fake_stripe_subscription(id: "sub_1"))

    Pay::Stripe.expects(:sleep).with(0.15).once

    pay_subscription = Pay::Stripe.sync_checkout_session("cs_1")
    assert_equal "sub_1", pay_subscription.processor_id
  end

  test "sync_checkout_session raises after exhausting retries" do
    error = ::Stripe::InvalidRequestError.new("No such checkout session", "id")
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).times(3).raises(error)
    Pay::Stripe.expects(:sleep).twice

    error = assert_raises(Pay::Stripe::Error) { Pay::Stripe.sync_checkout_session("cs_1", retries: 2) }
    assert_kind_of ::Stripe::InvalidRequestError, error.cause
  end

  test "sync_checkout_session wraps other Stripe errors without retrying" do
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).once.raises(::Stripe::APIConnectionError.new("Network error"))
    Pay::Stripe.expects(:sleep).never

    error = assert_raises(Pay::Stripe::Error) { Pay::Stripe.sync_checkout_session("cs_1", retries: 2) }
    assert_kind_of ::Stripe::APIConnectionError, error.cause
  end

  test "payment Checkout returns wait for payment before syncing the charge" do
    intent = {id: "pi_checkout", object: "payment_intent", latest_charge: {id: "ch_checkout", object: "charge"}}
    sessions = %w[unpaid paid].map do |status|
      ::Stripe::Checkout::Session.construct_from(mode: "payment", payment_status: status, customer: "cus_1234", payment_intent: intent)
    end
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).twice.returns(*sessions)

    assert_no_difference "Pay::Charge.count" do
      assert_nil Pay.sync(session_id: "cs_1")
    end

    ::Stripe::ChargeService.any_instance.expects(:retrieve).with("ch_checkout", has_key(:expand), {}).returns(fake_stripe_charge(id: "ch_checkout", payment_intent: nil))
    assert_difference "Pay::Charge.count", 1 do
      assert_equal "ch_checkout", Pay.sync(session_id: "cs_1").processor_id
    end
  end

  test "sync_checkout_session syncs setup mode sessions" do
    session = ::Stripe::Checkout::Session.construct_from(id: "cs_1", object: "checkout.session", mode: "setup", setup_intent: "seti_1", customer: "cus_1234")
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).returns(session)
    Pay::Stripe::PaymentMethod.expects(:sync_setup_intent).with("seti_1", stripe_account: "acct_1", customer: pay_customers(:stripe)).returns(:synced)

    assert_equal :synced, Pay::Stripe.sync_checkout_session("cs_1", stripe_account: "acct_1")
  end

  test "sync_checkout_session returns nil when a subscription session has no subscription" do
    session = ::Stripe::Checkout::Session.construct_from(id: "cs_1", object: "checkout.session", mode: "subscription", subscription: nil)
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).returns(session)
    Pay::Stripe::Subscription.expects(:sync).never

    assert_nil Pay::Stripe.sync_checkout_session("cs_1")
  end

  test "sync_checkout_session passes customer to client_options" do
    pay_customer = pay_customers(:stripe)
    session = ::Stripe::Checkout::Session.construct_from(id: "cs_1", object: "checkout.session", mode: "subscription", subscription: "sub_1", customer: pay_customer.processor_id)
    received = nil
    Pay::Stripe.client_options = ->(customer: nil, **) {
      received = customer
      nil
    }
    ::Stripe::Checkout::SessionService.any_instance.expects(:retrieve).returns(session)
    Pay::Stripe::Subscription.expects(:sync).with("sub_1", stripe_account: nil, customer: pay_customer).returns(:synced)

    assert_equal :synced, Pay::Stripe.sync_checkout_session("cs_1", customer: pay_customer)
    assert_equal pay_customer, received
  ensure
    Pay::Stripe.client_options = nil
  end

  test "Subscription.sync_from_checkout_session is deprecated in favor of sync_checkout_session" do
    Pay::Stripe.expects(:sync_checkout_session).with("cs_1", stripe_account: "acct_1").returns(:synced)

    assert_deprecated(/Pay::Stripe.sync_checkout_session/, Pay.deprecator) do
      assert_equal :synced, Pay::Stripe::Subscription.sync_from_checkout_session("cs_1", stripe_account: "acct_1")
    end
  end
end
