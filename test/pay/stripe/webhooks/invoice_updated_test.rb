require "test_helper"

class Pay::Stripe::Webhooks::InvoiceUpdatedTest < ActiveSupport::TestCase
  setup do
    @event = stripe_event("invoice.updated")
    @invoice = @event.data.object
    @pay_customer = pay_customers(:stripe)
    @subscription_id = @invoice.parent.subscription_details.subscription
    @local_subscription = create_stripe_subscription(processor_id: @subscription_id)
  end

  teardown do
    Pay::Stripe.apply_payment_method_to_subscriptions = nil
  end

  test "the method exits early if the event doesn't send an associated subscription_id" do
    # Set parent to nil, removing the subscription_id
    @invoice.stubs(:parent).returns(nil)

    # This should never trigger if subscription_id is nil
    Pay::Subscription.expects(:find_by_processor_and_id).never

    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "the method exits early without a database subscription record" do
    # Mock a failed DB lookup
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(nil)

    # Won't be hit if subscription doesn't exist in the database
    Pay::Stripe::Subscription.expects(:sync).never

    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "does NOT sync if the invoice in the event is NOT the latest_invoice" do
    # Mock a subscription with a different invoice id
    mock_stripe_sub = OpenStruct.new(latest_invoice: OpenStruct.new(id: "in_another_id"))
    @local_subscription.stubs(:stripe_object).returns(mock_stripe_sub)

    # Use the local object to stub the request
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(@local_subscription)

    Pay::Stripe::Subscription.expects(:sync).never

    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "SUCCESSFULLY syncs when the invoice ID matches the latest_invoice ID" do
    # Mock the object with an id that matches the event invoice
    mock_stripe_sub = OpenStruct.new(latest_invoice: OpenStruct.new(id: @invoice.id))
    @local_subscription.stubs(:stripe_object).returns(mock_stripe_sub)

    # Use the local object to stub the request
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(@local_subscription)

    Pay::Stripe::Subscription.expects(:sync).with(@subscription_id, stripe_account: nil, customer: @local_subscription.customer).once

    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "does NOT sync when the subscription has no latest_invoice" do
    @local_subscription.stubs(:stripe_object).returns(OpenStruct.new(latest_invoice: nil))
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(@local_subscription)
    Pay::Stripe::Subscription.expects(:sync).never

    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "syncs when the latest_invoice is stored as a bare ID that matches" do
    @local_subscription.stubs(:stripe_object).returns(OpenStruct.new(latest_invoice: @invoice.id))
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(@local_subscription)
    Pay::Stripe::Subscription.expects(:sync).with(@subscription_id, stripe_account: nil, customer: @local_subscription.customer).once

    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "makes a newer card used to pay the invoice the customer's default" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    stub_paid_invoice(paid_with_created: 200, default_created: 100)
    ::Stripe::CustomerService.any_instance.expects(:update).with(@pay_customer.processor_id, {invoice_settings: {default_payment_method: "pm_paid"}}, {}).once
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "keeps a default that's newer than the card used to pay the invoice" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    stub_paid_invoice(paid_with_created: 100, default_created: 200)
    ::Stripe::CustomerService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "clears the subscription's own payment method once the invoice is paid" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    stub_paid_invoice(paid_with_created: 100, default_created: 200)
    @local_subscription.update!(payment_method_id: "pm_old")
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(@subscription_id, has_entry(default_payment_method: ""), {}).once.returns(stub(default_payment_method: nil))
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
    assert_nil @local_subscription.reload.payment_method_id
  end

  test "clears the payment method of the subscription it just synced" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    stub_paid_invoice(paid_with_created: 100, default_created: 200)
    @local_subscription.stubs(:stripe_object).returns(OpenStruct.new(latest_invoice: "in_paid"))
    synced = Pay::Subscription.find(@local_subscription.id)
    synced.update!(payment_method_id: "pm_old")
    Pay::Stripe::Subscription.expects(:sync).with(@subscription_id, stripe_account: nil, customer: @local_subscription.customer).once.returns(synced)
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(@subscription_id, has_entry(default_payment_method: ""), {}).once.returns(stub(default_payment_method: nil))
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
    assert_nil synced.reload.payment_method_id
  end

  test "leaves the subscription's payment method when the invoice was paid with a card the customer didn't keep" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    stub_paid_invoice(paid_with_created: 200, default_created: 100, paid_with_customer: nil)
    @local_subscription.update!(payment_method_id: "pm_old")
    ::Stripe::CustomerService.any_instance.expects(:update).never
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "skips looking up the customer when the invoice was paid with their default" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    stub_paid_invoice(paid_with_created: 200, default_created: 100)
    pay_payment_methods(:stripe).update!(processor_id: "pm_paid")
    ::Stripe::CustomerService.any_instance.expects(:retrieve).never
    ::Stripe::CustomerService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "ignores invoice updates that aren't the payment" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    @event = paid_invoice_event(previous_attributes: {"metadata" => {}})
    @local_subscription.stubs(:stripe_object).returns(OpenStruct.new(latest_invoice: nil))
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(@local_subscription)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).never
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  test "doesn't look up the payment method by default" do
    stub_paid_invoice(paid_with_created: 200, default_created: 100)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).never
    ::Stripe::CustomerService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::InvoiceUpdated.new.call(@event)
  end

  private

  def stub_paid_invoice(paid_with_created:, default_created:, paid_with_customer: @pay_customer.processor_id)
    @event = paid_invoice_event(previous_attributes: {"status" => "open"})
    @local_subscription.stubs(:stripe_object).returns(OpenStruct.new(latest_invoice: nil))
    Pay::Subscription.stubs(:find_by_processor_and_id).returns(@local_subscription)
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).with({invoice: "in_paid", status: :paid}, {}).returns(::Stripe::ListObject.construct_from(object: "list", data: [{object: "invoice_payment", payment: {type: "payment_intent", payment_intent: "pi_paid"}}]))
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).with("pi_paid", {expand: ["payment_method"]}, {}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_paid", payment_method: {id: "pm_paid", object: "payment_method", customer: paid_with_customer, created: paid_with_created}))
    ::Stripe::CustomerService.any_instance.stubs(:retrieve).with(@pay_customer.processor_id, {expand: ["invoice_settings.default_payment_method"]}, {}).returns(::Stripe::Customer.construct_from(id: @pay_customer.processor_id, invoice_settings: {default_payment_method: {id: "pm_default", object: "payment_method", created: default_created}}))
  end

  def paid_invoice_event(previous_attributes:)
    ::Stripe::Event.construct_from(data: {
      object: {id: "in_paid", object: "invoice", status: "paid", collection_method: "charge_automatically", parent: {subscription_details: {subscription: @subscription_id}}},
      previous_attributes: previous_attributes
    })
  end
end
