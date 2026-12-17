require "test_helper"

class Pay::Stripe::Webhooks::CheckoutSessionCompletedTest < ActiveSupport::TestCase
  teardown do
    Pay::Stripe.apply_payment_method_to_subscriptions = nil
  end

  test "creates Pay::Customer if client_reference_id present and valid" do
    client_reference_id = Pay::Stripe.to_client_reference_id(users(:none))
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => client_reference_id}})
    Pay::Stripe::Subscription.expects(:sync)
    assert_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
  end

  test "handles client_reference_id if present but not valid" do
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => "invalid"}})
    Pay::Stripe::Subscription.expects(:sync)
    assert_no_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
  end

  test "delayed Checkout only records the charge on payment success, even on replay" do
    session = {"mode" => "payment", "customer" => "cus_1234", "payment_intent" => "pi_delayed", "subscription" => nil}
    pending = stripe_event("checkout.session.completed", account: "acct_1", overrides: {"object" => session.merge("payment_status" => "unpaid")})
    paid = stripe_event("checkout.session.completed", account: "acct_1", overrides: {"object" => session.merge("payment_status" => "paid")})

    assert_no_difference "Pay::Charge.count" do
      Pay::Webhooks.instrument(type: "stripe.checkout.session.completed", event: pending)
    end

    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_delayed", latest_charge: "ch_delayed")
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_delayed", {}, {stripe_account: "acct_1"}).twice.returns(intent)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).with("ch_delayed", has_key(:expand), {stripe_account: "acct_1"}).twice.returns(fake_stripe_charge(id: "ch_delayed", payment_intent: nil))
    assert_difference "Pay::Charge.count", 1 do
      2.times { Pay::Webhooks.instrument(type: "stripe.checkout.session.async_payment_succeeded", event: paid) }
    end
    assert_equal "acct_1", pay_customers(:stripe).charges.find_by!(processor_id: "ch_delayed").stripe_account
  end

  test "an unpaid session links the owner so a later capture can record the purchase" do
    reference = Pay::Stripe.to_client_reference_id(users(:none))
    session = {"client_reference_id" => reference, "mode" => "payment", "payment_status" => "unpaid",
               "customer" => "cus_manual", "payment_intent" => "pi_manual", "subscription" => nil}
    event = stripe_event("checkout.session.completed", overrides: {"object" => session})

    assert_no_difference "Pay::Charge.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end

    captured = fake_stripe_charge(id: "ch_manual", customer: "cus_manual", payment_intent: nil, captured: true)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(captured)
    Pay::Webhooks.instrument(type: "stripe.charge.captured", event: ::Stripe::Event.construct_from(data: {object: captured}))
    assert_equal users(:none), Pay::Stripe::Charge.find_by!(processor_id: "ch_manual").owner
  end

  test "checkout session completed syncs latest charge" do
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"payment_intent" => "pi_1234", "latest_charge" => "ch_1234", "subscription" => nil}})
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1234", latest_charge: ::Stripe::Charge.construct_from(id: "ch_1234")))
    Pay::Stripe::Charge.expects(:sync)
    assert_no_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
  end

  test "does not clear an existing processor_id when the session has no customer" do
    pay_customer = pay_customers(:stripe)
    client_reference_id = Pay::Stripe.to_client_reference_id(pay_customer.owner)
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => client_reference_id, "customer" => nil, "subscription" => nil}})
    assert_no_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
    assert_equal "cus_1234", pay_customer.reload.processor_id
  end

  test "associates the owner with the connected account from the event" do
    client_reference_id = Pay::Stripe.to_client_reference_id(users(:none))
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => client_reference_id}}, account: "acct_123")
    Pay::Stripe::Subscription.expects(:sync).with(event.data.object.subscription, stripe_account: "acct_123", customer: instance_of(Pay::Stripe::Customer))
    assert_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
    pay_customer = users(:none).pay_customers.last
    assert_equal event.data.object.customer, pay_customer.processor_id
    assert_equal "acct_123", pay_customer.stripe_account
  end

  test "does not overwrite an existing processor_id with a different customer" do
    pay_customer = pay_customers(:stripe)
    client_reference_id = Pay::Stripe.to_client_reference_id(pay_customer.owner)
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => client_reference_id, "customer" => "cus_other", "subscription" => nil}})

    Rails.logger.expects(:error).with(includes("cus_1234", "cus_other"))
    assert_no_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
    assert_equal "cus_1234", pay_customer.reload.processor_id
  end

  test "sets processor_id on an existing customer whose processor_id is blank" do
    pay_customer = pay_customers(:stripe)
    pay_customer.update!(processor_id: nil)
    client_reference_id = Pay::Stripe.to_client_reference_id(pay_customer.owner)
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => client_reference_id, "customer" => "cus_new", "subscription" => nil}})

    assert_no_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
    assert_equal "cus_new", pay_customer.reload.processor_id
  end

  test "returns existing customer when processor_id already matches" do
    pay_customer = pay_customers(:stripe)
    client_reference_id = Pay::Stripe.to_client_reference_id(pay_customer.owner)
    event = stripe_event("checkout.session.completed", overrides: {"object" => {"client_reference_id" => client_reference_id, "customer" => pay_customer.processor_id}})

    Pay::Stripe::Subscription.expects(:sync).with(event.data.object.subscription, stripe_account: nil, customer: pay_customer)
    assert_no_difference "Pay::Customer.count" do
      Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(event)
    end
  end

  test "moves the subscription's payment method to the customer when payment methods apply to subscriptions" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    pay_subscription = checkout_subscription(payment_method_id: "pm_checkout")
    ::Stripe::CustomerService.any_instance.expects(:update).with(pay_subscription.customer.processor_id, {invoice_settings: {default_payment_method: "pm_checkout"}}, {}).once
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(pay_subscription.processor_id, has_entry(default_payment_method: ""), {}).once.returns(stub(default_payment_method: nil))
    Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(stripe_event("checkout.session.completed"))
  end

  test "leaves subscriptions paid by sending invoices alone" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    checkout_subscription(payment_method_id: "pm_checkout").update!(object: {"collection_method" => "send_invoice"})
    ::Stripe::CustomerService.any_instance.expects(:update).never
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(stripe_event("checkout.session.completed"))
  end

  test "leaves the customer alone when Checkout saved no payment method" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    checkout_subscription(payment_method_id: nil)
    ::Stripe::CustomerService.any_instance.expects(:update).never
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(stripe_event("checkout.session.completed"))
  end

  test "keeps Checkout's payment method on the subscription by default" do
    checkout_subscription(payment_method_id: "pm_checkout")
    ::Stripe::CustomerService.any_instance.expects(:update).never
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::CheckoutSessionCompleted.new.call(stripe_event("checkout.session.completed"))
  end

  private

  def checkout_subscription(payment_method_id:)
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(payment_method_id: payment_method_id, object: {"collection_method" => "charge_automatically"})
    Pay::Stripe::Subscription.expects(:sync).returns(pay_subscription)
    pay_subscription
  end
end
