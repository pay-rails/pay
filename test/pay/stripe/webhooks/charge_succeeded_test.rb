require "test_helper"

class Pay::Stripe::Webhooks::ChargeSucceededTest < ActiveSupport::TestCase
  setup do
    @event = stripe_event("charge.succeeded")
  end

  test "a charge is created" do
    pay_customers(:stripe).update(processor_id: @event.data.object.customer)

    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(@event.data.object)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).returns([])

    # Make sure enqueues the receipt email
    assert_enqueued_jobs 1 do
      Pay::Stripe::Webhooks::ChargeSucceeded.new.call(@event)
    end
  end

  test "manual capture sends one receipt after capture even if the events are redelivered" do
    customer = pay_customers(:stripe)
    authorization = fake_stripe_charge(amount: 29_00, captured: false, amount_captured: 0, payment_intent: nil)
    captured = fake_stripe_charge(amount: 29_00, captured: true, amount_captured: 11_00, payment_intent: nil)
    event = ::Stripe::Event.construct_from(data: {object: authorization})
    ::Stripe::ChargeService.any_instance.expects(:retrieve).times(3).returns(authorization, captured, captured)

    assert_no_enqueued_emails do
      Pay::Webhooks.instrument(type: "stripe.charge.succeeded", event: event)
    end
    charge = customer.charges.find_by!(processor_id: authorization.id)
    assert_nil charge.receipt_sent_at

    assert_enqueued_emails 1 do
      Pay::Webhooks.instrument(type: "stripe.charge.captured", event: ::Stripe::Event.construct_from(data: {object: captured}))
      Pay::Webhooks.instrument(type: "stripe.charge.succeeded", event: event)
    end
    assert_equal 11_00, charge.reload.amount
    assert_not_nil charge.receipt_sent_at
  end

  test "an interim capture does not claim the final receipt" do
    interim = fake_stripe_charge(amount: 29_00, amount_captured: 5_00, captured: false, payment_intent: nil)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(interim)

    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::ChargeSucceeded.new.call(::Stripe::Event.construct_from(data: {object: interim}))
    end
  end

  test "an authorization released without a payment has no receipt" do
    released = fake_stripe_charge(amount: 29_00, amount_captured: 0, captured: true, payment_intent: nil)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(released)

    assert_no_enqueued_emails do
      Pay::Webhooks.instrument(type: "stripe.charge.captured", event: ::Stripe::Event.construct_from(data: {object: released}))
    end
  end

  test "a manual payment intent sends the receipt even without a charge.captured event" do
    assert_manual_capture_receipt(capture_method: "manual")
  end

  test "a card-level manual capture overrides the intent's automatic capture method" do
    assert_manual_capture_receipt(capture_method: "automatic_async", payment_method_options: {card: {capture_method: "manual"}})
  end

  test "Terminal payments with manual capture preferred can send the receipt from the intent" do
    assert_manual_capture_receipt(method: "card_present", capture_method: "manual", payment_method_options: {card_present: {capture_method: "manual_preferred"}})
  end

  test "automatic payment intents leave the receipt to charge.succeeded" do
    captured = fake_stripe_charge(captured: true, payment_intent: "pi_123")
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_123", capture_method: "automatic", customer: captured.customer, latest_charge: captured.id, payment_method_options: {klarna: {capture_method: "manual"}})
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).returns(intent)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(captured)
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])

    assert_no_enqueued_emails do
      Pay::Webhooks.instrument(type: "stripe.payment_intent.succeeded", event: ::Stripe::Event.construct_from(data: {object: intent}))
    end
  end

  test "a redelivered event doesn't send the receipt again" do
    pay_customers(:stripe).update(processor_id: @event.data.object.customer)
    ::Stripe::ChargeService.any_instance.stubs(:retrieve).returns(@event.data.object)
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])

    assert_enqueued_jobs 1 do
      2.times { Pay::Stripe::Webhooks::ChargeSucceeded.new.call(@event) }
    end
  end

  private

  def assert_manual_capture_receipt(method: "card", **options)
    details = {"type" => method, method => {brand: "visa"}}
    captured = fake_stripe_charge(amount: 29_00, amount_captured: 11_00, captured: true, payment_intent: "pi_123", payment_method_details: details)
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_123", customer: captured.customer, latest_charge: captured.id, **options)
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).returns(intent)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).twice.returns(captured)
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])

    assert_enqueued_emails 1 do
      Pay::Webhooks.instrument(type: "stripe.payment_intent.succeeded", event: ::Stripe::Event.construct_from(data: {object: intent}))
    end
    assert_no_enqueued_emails do
      Pay::Webhooks.instrument(type: "stripe.charge.captured", event: ::Stripe::Event.construct_from(data: {object: captured}))
    end
  end
end
