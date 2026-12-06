require "test_helper"

class Pay::Stripe::Webhooks::CustomerUpdatedTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:stripe)
  end

  teardown do
    Pay::Stripe.apply_payment_method_to_subscriptions = nil
  end

  test "removes default payment method if default payment method set to null" do
    event = stripe_event("customer.updated")
    expect_stripe_customer_lookup
    assert_not_nil @pay_customer.default_payment_method
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(event)
    @pay_customer.reload
    assert_nil @pay_customer.default_payment_method
  end

  test "stripe is not called if user can't be found" do
    event = stripe_event("customer.updated", overrides: {"object" => {"id" => "missing"}})
    Pay::Stripe::Customer.any_instance.expects(:sync_payment_method_from_stripe).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(event)
  end

  test "stripe invoice credit balance is updated" do
    event = stripe_event("customer.updated")
    expect_stripe_customer_lookup
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(event)
    @pay_customer.reload
    assert_equal "usd", @pay_customer.currency
    assert_equal 12345, @pay_customer.invoice_credit_balance["usd"]
  end

  test "retries past due subscriptions when the default payment method changes" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: nil)
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    Pay::Stripe::Subscription.any_instance.expects(:pay_open_invoices).once
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "skips past due subscriptions with their own payment method when the default payment method changes" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: "pm_custom")
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    Pay::Stripe::Subscription.any_instance.expects(:pay_open_invoices).never
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "does not retry past due subscriptions when the default payment method is removed" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: nil)
    expect_stripe_customer_lookup
    Pay::Stripe::Subscription.any_instance.expects(:pay_open_invoices).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "does not retry past due subscriptions when other attributes change" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: nil)
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    Pay::Stripe::Subscription.any_instance.expects(:pay_open_invoices).never
    event = stripe_event("customer.updated")
    event.data.previous_attributes = {email: "old@example.org"}
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(event)
  end

  test "moves subscriptions with their own payment method to the new default before retrying past due ones" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    subscription = pay_subscriptions(:stripe)
    subscription.update!(status: :past_due, payment_method_id: "pm_custom")
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(subscription.processor_id, has_entry(default_payment_method: ""), {}).once.returns(stub(default_payment_method: nil))
    Pay::Stripe::Subscription.any_instance.expects(:pay_open_invoices).once
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
    assert_nil subscription.reload.payment_method_id
  end

  test "leaves subscriptions paid by sending invoices on their own payment method" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    pay_subscriptions(:stripe).update!(payment_method_id: "pm_custom", object: {"collection_method" => "send_invoice"})
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "clears a subscription payment method that matches the new default" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    subscription = pay_subscriptions(:stripe)
    subscription.update!(payment_method_id: "pm_2000")
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(subscription.processor_id, has_entry(default_payment_method: ""), {}).once.returns(stub(default_payment_method: nil))
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
    assert_nil subscription.reload.payment_method_id
  end

  test "does not retry past due subscriptions paid by sending invoices" do
    pay_subscriptions(:stripe).update!(status: :past_due, payment_method_id: nil, object: {"collection_method" => "send_invoice"})
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    Pay::Stripe::Subscription.any_instance.expects(:pay_open_invoices).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  private

  def expect_stripe_customer_lookup(default_payment_method: nil)
    Pay::Stripe::Customer.any_instance.expects(:api_record).returns(::Stripe::Customer.construct_from(
      invoice_credit_balance: Stripe::Util.convert_to_stripe_object({usd: 12345}),
      invoice_settings: Stripe::Util.convert_to_stripe_object({default_payment_method: default_payment_method}),
      currency: "usd"
    ))
  end
end
