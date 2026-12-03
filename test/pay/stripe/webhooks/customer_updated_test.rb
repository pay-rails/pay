require "test_helper"

class Pay::Stripe::Webhooks::CustomerUpdatedTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:stripe)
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
    open_invoices = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [{id: "in_1000", object: "invoice"}])
    ::Stripe::InvoiceService.any_instance.expects(:list).with({subscription: "sub_1", status: :open}, {}).returns(open_invoices)
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1000", {off_session: true}, {})
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "skips past due subscriptions with their own payment method when the default payment method changes" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: "pm_custom")
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    ::Stripe::InvoiceService.any_instance.expects(:list).never
    ::Stripe::InvoiceService.any_instance.expects(:pay).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "continues retrying remaining open invoices when one fails" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: nil)
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    open_invoices = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [
      {id: "in_1000", object: "invoice"},
      {id: "in_1001", object: "invoice"}
    ])
    ::Stripe::InvoiceService.any_instance.expects(:list).with({subscription: "sub_1", status: :open}, {}).returns(open_invoices)
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1000", {off_session: true}, {}).raises(::Stripe::CardError.new("Requires action", nil, code: "invoice_payment_intent_requires_action"))
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1001", {off_session: true}, {})
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "does not retry past due subscriptions when the default payment method is removed" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: nil)
    expect_stripe_customer_lookup
    ::Stripe::InvoiceService.any_instance.expects(:list).never
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(stripe_event("customer.updated"))
  end

  test "does not retry past due subscriptions when other attributes change" do
    @pay_customer.subscriptions.update_all(status: :past_due, payment_method_id: nil)
    expect_stripe_customer_lookup(default_payment_method: "pm_2000")
    Pay::Stripe::PaymentMethod.expects(:sync)
    ::Stripe::InvoiceService.any_instance.expects(:list).never
    event = stripe_event("customer.updated")
    event.data.previous_attributes = {email: "old@example.org"}
    Pay::Stripe::Webhooks::CustomerUpdated.new.call(event)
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
