require "test_helper"

class Pay::Stripe::SubscriptionTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:stripe)
  end

  test "stripe sync skips subscription without customer" do
    @pay_customer.update!(processor_id: nil)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(customer: nil, status: "past_due"))
    assert_nil pay_subscription
  end

  test "stripe past_due is not active" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(status: "past_due"))
    refute pay_subscription.active?
  end

  test "destroying a Stripe customer also cancels subscriptions with paused collection" do
    customer = users(:none).set_payment_processor(:stripe, processor_id: "cus_deleting")
    subscription = create_stripe_subscription(customer: customer, processor_id: "sub_paused", pause_behavior: "void", pause_starts_at: 1.day.ago)
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(subscription.processor_id, anything, {})
      .returns(stripe_event("subscription.deleted").data.object)

    customer.destroy!
    refute Pay::Subscription.exists?(subscription.id)
  end

  test "stripe incomplete is not active" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(status: "incomplete"))
    refute pay_subscription.active?
  end

  test "stripe change subscription quantity" do
    subscription = subscribe
    subscription.change_quantity(5)
    stripe_subscription = subscription.api_record
    assert_equal 5, stripe_subscription.items.first.quantity
    assert_equal 5, subscription.quantity
  end

  test "stripe change subscription quantity updates the subscription item" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(object: fake_stripe_subscription(id: "sub_1").to_hash)
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    ::Stripe::SubscriptionItemService.any_instance.expects(:update).with("si_1", {quantity: 3}, {}).returns(::Stripe::SubscriptionItem.construct_from(id: "si_1", object: "subscription_item", quantity: 3))

    pay_subscription.change_quantity(3)

    assert_equal 3, pay_subscription.reload.quantity
    assert_equal 3, pay_subscription.subscription_items.first.quantity
  end

  test "stripe change_quantity rejects unsaved changes before updating Stripe" do
    subscription = pay_subscriptions(:stripe)
    subscription.update!(object: fake_stripe_subscription(id: "sub_1").to_hash)
    subscription.name = "new name"
    ::Stripe::SubscriptionItemService.any_instance.expects(:update).never

    assert_raises(Pay::Stripe::Error) { subscription.change_quantity(3) }
    assert_equal "new name", subscription.name
  end

  test "stripe changing an add-on quantity preserves the primary quantity on swap" do
    subscription = fake_stripe_subscription(id: "sub_1")
    subscription.items.data << ::Stripe::SubscriptionItem.construct_from(id: "si_other", object: "subscription_item", price: {id: "addon"}, quantity: 1)
    pay_subscription = Pay::Stripe::Subscription.sync("sub_1", object: subscription)
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).never
    ::Stripe::SubscriptionItemService.any_instance.expects(:update).with("si_1", {quantity: 3}, {})
      .returns(::Stripe::SubscriptionItem.construct_from(id: "si_1", object: "subscription_item", quantity: 3))
    ::Stripe::SubscriptionItemService.any_instance.expects(:update).with("si_other", {quantity: 2, proration_behavior: "none"}, {})
      .returns(::Stripe::SubscriptionItem.construct_from(id: "si_other", object: "subscription_item", quantity: 2))

    Pay::Stripe::Subscription.find(pay_subscription.id).change_quantity(3, subscription_item_id: "si_1")
    pay_subscription.change_quantity(2, subscription_item_id: "si_other", proration_behavior: "none")

    assert_equal 3, pay_subscription.quantity
    assert_equal [3, 2], pay_subscription.subscription_items.map(&:quantity)
    expects_swap_update(has_entry(items: [{id: "si_1", plan: "price_new", quantity: 3}]))
    pay_subscription.swap("price_new")
  end

  test "stripe can swap a subscription" do
    subscription = subscribe(plan: "small-monthly")
    subscription.swap("small-annual")
    assert_equal "default", subscription.name
    assert_equal "small-annual", subscription.processor_plan
  end

  test "stripe can swap a subscription and reset billing cycle" do
    subscription = subscribe(plan: "small-monthly")
    subscription.swap("small-annual", billing_cycle_anchor: "now")
    assert_equal "default", subscription.name
    assert_equal "small-annual", subscription.processor_plan
  end

  test "stripe can pause and resume a subscription" do
    travel_to_cassette do
      pay_subscription = subscribe(plan: "small-monthly")

      pay_subscription.pause(behavior: "void", resumes_at: 1.month.from_now.to_i)
      assert pay_subscription.paused?
      assert_equal "void", pay_subscription.pause_behavior
      assert pay_subscription.pause_resumes_at > 21.days.from_now

      # Ensure Stripe record is paused
      assert_equal "void", pay_subscription.api_record.pause_collection.behavior

      pay_subscription.resume
      refute pay_subscription.paused?
      assert_nil pay_subscription.pause_behavior
      assert_nil pay_subscription.pause_resumes_at

      # Ensure Stripe record is unpaused
      assert_nil pay_subscription.api_record.pause_collection
    end
  end

  test "cancel_now when scheduled for cancellation" do
    travel_to_cassette do
      subscription = subscribe
      subscription.cancel
      assert subscription.active?
      assert subscription.ends_at?
      subscription.cancel_now!
      # Travel since we froze time
      travel 1.minute
      refute subscription.active?
      assert subscription.ends_at.past?
    end
  end

  test "cancel_now when on trial" do
    travel_to_cassette do
      subscription = subscribe(trial_period_days: 14)
      assert subscription.active?
      assert subscription.on_trial?
      subscription.cancel_now!
      travel 1.minute
      refute subscription.active?
      refute subscription.on_trial?
    end
  end

  test "sync Pay::Subscription retains custom name" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription, name: "Custom")
    assert_equal "Custom", pay_subscription.name
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)
    assert_equal "Custom", pay_subscription.name
  end

  test "sync stripe subscription by ID" do
    assert_difference "Pay::Subscription.count" do
      ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns(fake_stripe_subscription)
      Pay::Stripe::Subscription.sync("123")
    end
  end

  test "sync stores subscription metadata" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)
    assert_equal({"license_id" => 1}, pay_subscription.metadata)
  end

  test "sync uses name from subscription metadata" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(metadata: {"pay_name" => "test-subscription"}))
    assert_equal "test-subscription", pay_subscription.name
  end

  test "sync stripe subscription ignores when customer is missing" do
    assert_no_difference "Pay::Subscription.count" do
      Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(customer: "missing"))
    end
  end

  test "sync stripe subscription sets created_at" do
    fake_subscription = fake_stripe_subscription(created: 1488987924)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal 1488987924, pay_subscription.created_at.to_i
  end

  test "sync stripe subscription sets current_period_start" do
    fake_subscription = fake_stripe_subscription
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal fake_subscription.items.first.current_period_start, pay_subscription.current_period_start.to_i
  end

  test "sync stripe subscription sets current_period_end" do
    fake_subscription = fake_stripe_subscription
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal 1488987924, pay_subscription.current_period_end.to_i
  end

  test "sync stripe subscription sets ends_at when canceling at period end" do
    fake_subscription = fake_stripe_subscription(cancel_at_period_end: true)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_not_nil pay_subscription.ends_at
  end

  test "sync stripe subscription sets ends_at when ended" do
    fake_subscription = fake_stripe_subscription(ended_at: 1488987924)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal 1488987924, pay_subscription.ends_at.to_i
  end

  test "sync stripe subscription has nil trial_ends_at without trial" do
    fake_subscription = fake_stripe_subscription(ended_at: 1488987924)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_nil pay_subscription.trial_ends_at
  end

  test "sync stripe subscription sets trial_ends_at with trial" do
    fake_subscription = fake_stripe_subscription(trial_end: 1488987924)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal 1488987924, pay_subscription.trial_ends_at.to_i
  end

  test "sync stripe subscription keeps trial_ends_at when subscription canceled after trial end" do
    fake_subscription = fake_stripe_subscription(trial_end: 1488987924, ended_at: 1650479887)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal 1488987924, pay_subscription.trial_ends_at.to_i
  end

  test "sync stripe subscription sets trial_ends_at to ended_at when subscription canceled before trial end" do
    fake_subscription = fake_stripe_subscription(trial_end: 1650479887, ended_at: 1488987924)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_subscription)
    assert_equal 1488987924, pay_subscription.trial_ends_at.to_i
  end

  test "it will throw an error if the passed argument is not a string" do
    Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)

    assert_raises ArgumentError do
      @pay_customer.subscription.swap({invalid: :object})
    end
  end

  test "stripe resume on grace period" do
    travel_to_cassette do
      subscription = subscribe
      subscription.cancel
      assert_not_nil subscription.ends_at
      subscription.resume
      assert_nil subscription.ends_at
      assert_equal "active", subscription.status
    end
  end

  test "it will throw an error if subscription cannot be resumed" do
    Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)

    refute @pay_customer.subscription.resumable?
    assert_raises Pay::Error do
      @pay_customer.subscription.resume
    end
  end

  test "stripe subscription with paused status is paused" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(status: "paused"))

    assert pay_subscription.paused?
    assert pay_subscription.pause_active?
    assert pay_subscription.resumable?
    refute pay_subscription.active?
    refute pay_subscription.on_grace_period?
  end

  test "stripe resume with paused status resumes the subscription" do
    pay_subscription = paused_stripe_subscription
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).never
    ::Stripe::SubscriptionService.any_instance.expects(:resume).with("sub_1", has_key(:expand), {}).returns(fake_stripe_subscription(id: "sub_1", status: "active"))

    assert pay_subscription.resume

    assert_equal "active", pay_subscription.status
    refute pay_subscription.paused?
    assert pay_subscription.active?
  end

  test "stripe resume with paused status passes options to Stripe" do
    pay_subscription = paused_stripe_subscription
    ::Stripe::SubscriptionService.any_instance.expects(:resume).with("sub_1", has_entry(billing_cycle_anchor: "unchanged"), {}).returns(fake_stripe_subscription(id: "sub_1", status: "active"))

    pay_subscription.resume(billing_cycle_anchor: "unchanged")
  end

  test "stripe resume with paused status raises when the invoice needs a payment method" do
    pay_subscription = paused_stripe_subscription
    ::Stripe::SubscriptionService.any_instance.expects(:resume).returns(fake_stripe_subscription(id: "sub_1", status: "paused", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_1")))
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_1", {}, {}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "requires_payment_method"))

    assert_raises(Pay::InvalidPaymentMethod) { pay_subscription.resume }

    assert pay_subscription.reload.paused?
    refute pay_subscription.active?
  end

  test "stripe resume with paused status raises when the invoice needs authentication" do
    pay_subscription = paused_stripe_subscription
    ::Stripe::SubscriptionService.any_instance.expects(:resume).returns(fake_stripe_subscription(id: "sub_1", status: "paused", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_1")))
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_1", {}, {}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "requires_action"))

    exception = assert_raises(Pay::ActionRequired) { pay_subscription.resume }

    assert_equal "pi_1", exception.payment.id
    assert pay_subscription.reload.paused?
  end

  test "stripe resume with paused status stays paused while the payment is processing" do
    pay_subscription = paused_stripe_subscription
    ::Stripe::SubscriptionService.any_instance.expects(:resume).returns(fake_stripe_subscription(id: "sub_1", status: "paused", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_1")))
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_1", {}, {}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "processing"))

    assert pay_subscription.resume

    assert pay_subscription.paused?
    refute pay_subscription.active?
  end

  test "syncing multiple subscription items" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(items: {
      object: "list",
      data: [
        {
          id: "si_KjcLsWCXBgVRuU",
          object: "subscription_item",
          created: 1638904425,
          metadata: {},
          price: {
            id: "large-monthly"
          },
          quantity: 1
        },
        {
          id: "si_KjcL6OioIsoeuz",
          object: "subscription_item",
          created: 1638904425,
          metadata: {},
          price: {
            id: "personal"
          },
          quantity: 1
        }
      ],
      has_more: false,
      total_count: 2,
      url: "/v1/subscription_items?subscription=sub_1K496iKXBGcbgpbZSrTl9uTg"
    }))

    assert_equal 2, pay_subscription.stripe_object.items.data.length
  end

  test "subscription with a metered billing subscription item should have a quantity of 0" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription_with_metered_item)

    assert_equal 0, pay_subscription.quantity
  end

  test "#metered returns true if subscription has metered subscription items" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription_with_metered_item)
    assert pay_subscription.metered
  end

  test "#metered returns false if subscription does not have metered subscription items" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)
    refute pay_subscription.metered
  end

  test ".metered returns all subscriptions that have a metered billing subscription item associated" do
    assert_equal [pay_subscriptions(:stripe_with_items)], Pay::Subscription.metered.to_a
  end

  test "metered_subscription_item" do
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription_with_metered_item)
    assert_equal "metered", pay_subscription.metered_subscription_item.price.recurring.usage_type
  end

  test "stripe syncs pause_collection resumes_at to pause_resumes_at" do
    freeze_time
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(pause_collection: {behavior: "void", resumes_at: 30.days.from_now}, current_period_end: 1.day.from_now))
    assert_equal pay_subscription.pause_resumes_at, 30.days.from_now
  end

  test "stripe pause_behavior void sets pause_starts_at" do
    freeze_time
    pay_subscription = sync_paused_subscription(behavior: "void", current_period_end: 1.day.from_now)
    assert_equal 1.day.from_now, pay_subscription.pause_starts_at
  end

  test "stripe pause_behavior mark_uncollectible does not set pause_starts_at" do
    pay_subscription = sync_paused_subscription(behavior: "mark_uncollectible", current_period_end: 1.day.from_now)
    assert_nil pay_subscription.pause_starts_at
  end

  test "stripe pause_behavior keep_as_draft does not set pause_starts_at" do
    pay_subscription = sync_paused_subscription(behavior: "keep_as_draft", current_period_end: 1.day.from_now)
    assert_nil pay_subscription.pause_starts_at
  end

  test "stripe pause_behavior void grace period" do
    pay_subscription = sync_paused_subscription(behavior: "void", current_period_end: 1.day.from_now)
    assert pay_subscription.will_pause?
    refute pay_subscription.pause_active?
    assert pay_subscription.on_grace_period?
    assert pay_subscription.active?
  end

  test "stripe pause_behavior void after grace period" do
    pay_subscription = sync_paused_subscription(behavior: "void", current_period_end: 1.day.ago)
    refute pay_subscription.will_pause?
    assert pay_subscription.pause_active?
    refute pay_subscription.on_grace_period?
    refute pay_subscription.active?
  end

  test "stripe pause_behavior mark_uncollectible has no grace period and stays active" do
    pay_subscription = sync_paused_subscription(behavior: "mark_uncollectible", current_period_end: 1.day.from_now)
    refute pay_subscription.on_grace_period?
    assert pay_subscription.active?
  end

  test "stripe pause_behavior keep_as_draft has no grace period and stays active" do
    pay_subscription = sync_paused_subscription(behavior: "keep_as_draft", current_period_end: 1.day.from_now)
    refute pay_subscription.on_grace_period?
    assert pay_subscription.active?
  end

  test "stripe subscription syncs payment method association if string" do
    payment_method = pay_payment_methods(:stripe)
    Pay::Stripe::PaymentMethod.stubs(:sync).returns(payment_method)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(default_payment_method: "pm_1000"))
    assert_equal payment_method, pay_subscription.payment_method
  end

  test "stripe subscription syncs payment method association if object" do
    payment_method = pay_payment_methods(:stripe)
    Pay::Stripe::PaymentMethod.stubs(:sync).returns(payment_method)
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(default_payment_method: fake_stripe_payment_method(id: "pm_1000")))
    assert_equal payment_method, pay_subscription.payment_method
  end

  test "stripe subscription sync clears payment method when removed from subscription" do
    Pay::Stripe::PaymentMethod.stubs(:sync).returns(pay_payment_methods(:stripe))
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(default_payment_method: "pm_1000"))
    assert_equal "pm_1000", pay_subscription.payment_method_id

    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(default_payment_method: nil))
    assert_nil pay_subscription.reload.payment_method_id
  end

  test "stripe change subscription default payment method" do
    subscription = subscribe

    payment_method = ::Stripe::PaymentMethod.attach("pm_card_discover", {customer: @pay_customer.processor_id})
    subscription.update_payment_method payment_method.id
    assert_equal payment_method.id, subscription.payment_method_id
    assert_equal payment_method.id, subscription.api_record.default_payment_method.id

    subscription.update_payment_method ""
    assert_nil subscription.payment_method_id
    assert_nil subscription.api_record.default_payment_method
  end

  test "stripe pay_open_invoices pays each open invoice off-session" do
    pay_subscription = pay_subscriptions(:stripe)
    open_invoices = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [{id: "in_1000", object: "invoice"}])
    ::Stripe::InvoiceService.any_instance.expects(:list).with({subscription: "sub_1", status: :open}, {}).returns(open_invoices)
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1000", {off_session: true}, {})

    pay_subscription.pay_open_invoices
  end

  test "stripe pay_open_invoices continues paying remaining open invoices when one fails" do
    pay_subscription = pay_subscriptions(:stripe)
    open_invoices = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [
      {id: "in_1000", object: "invoice"},
      {id: "in_1001", object: "invoice"}
    ])
    ::Stripe::InvoiceService.any_instance.expects(:list).with({subscription: "sub_1", status: :open}, {}).returns(open_invoices)
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1000", {off_session: true}, {}).raises(::Stripe::CardError.new("Requires action", nil, code: "invoice_payment_intent_requires_action"))
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1001", {off_session: true}, {})

    pay_subscription.pay_open_invoices
  end

  test "stripe pay_open_invoices raises Pay::Stripe::Error on non-card Stripe errors" do
    pay_subscription = pay_subscriptions(:stripe)
    open_invoices = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [{id: "in_1000", object: "invoice"}])
    ::Stripe::InvoiceService.any_instance.expects(:list).with({subscription: "sub_1", status: :open}, {}).returns(open_invoices)
    ::Stripe::InvoiceService.any_instance.expects(:pay).with("in_1000", {off_session: true}, {}).raises(::Stripe::APIConnectionError.new("Network error"))

    assert_raises(Pay::Stripe::Error) { pay_subscription.pay_open_invoices }
  end

  test "stripe latest_payment returns the payment intent of the latest invoice" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.api_record = fake_stripe_subscription(latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_1000"))
    payment_intent = ::Stripe::PaymentIntent.construct_from(id: "pi_1000", object: "payment_intent", status: "succeeded")
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_1000", {}, {}).returns(payment_intent)

    assert_equal payment_intent, pay_subscription.latest_payment
  end

  test "stripe latest_payment is nil when the latest invoice has no payment" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.api_record = fake_stripe_subscription(latest_invoice: fake_stripe_open_invoice(payment_intent: nil))
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).never

    assert_nil pay_subscription.latest_payment
  end

  test "stripe sync passes the customer's stripe_account to the payment method sync" do
    @pay_customer.update!(stripe_account: "acct_123")
    Pay::Stripe::PaymentMethod.expects(:sync).with("pm_1000", stripe_account: "acct_123", customer: @pay_customer).returns(pay_payment_methods(:stripe))
    pay_subscription = Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(default_payment_method: "pm_1000"))
    assert_equal "acct_123", pay_subscription.stripe_account
  end

  test "stripe retry_failed_payment uses the new invoice after sync!" do
    subscription = pay_subscriptions(:stripe)
    subscription.api_record = fake_stripe_subscription(id: "sub_1", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_old"))
    updated = fake_stripe_subscription(id: "sub_1", status: "past_due", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_new"))
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).once.returns(updated)
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_new", {}, {}).returns(::Stripe::PaymentIntent.construct_from(status: "requires_confirmation"))
    ::Stripe::PaymentIntentService.any_instance.expects(:confirm).with("pi_new", {}, {}).returns(::Stripe::PaymentIntent.construct_from(status: "succeeded"))

    assert_same subscription, subscription.sync!
    assert_equal "past_due", subscription.status
    subscription.retry_failed_payment
  end

  test "stripe sync! uses the supplied subscription for the latest payment" do
    subscription = pay_subscriptions(:stripe)
    subscription.api_record = fake_stripe_subscription(id: "sub_1", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_old"))
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).never
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).never

    subscription.sync!(object: fake_stripe_subscription(id: "sub_1", latest_invoice: nil))

    assert_nil subscription.latest_payment
  end

  test "stripe sync! with an unexpanded invoice fetches the details on the next payment lookup" do
    subscription = pay_subscriptions(:stripe)
    subscription.sync!(object: fake_stripe_subscription(id: "sub_1", latest_invoice: "in_1000"))

    expanded = fake_stripe_subscription(id: "sub_1", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_new"))
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).with("sub_1", has_key(:expand), {}).returns(expanded)
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_new")
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_new", {}, {}).returns(intent)

    assert_equal intent, subscription.latest_payment
  end

  test "stripe sync! with an unexpanded setup intent refreshes the client secret" do
    subscription = pay_subscriptions(:stripe)
    subscription.sync!(object: fake_stripe_subscription(id: "sub_1", pending_setup_intent: "seti_1", latest_invoice: nil))
    expanded = fake_stripe_subscription(id: "sub_1", pending_setup_intent: {id: "seti_1", client_secret: "updated"})
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).returns(expanded)

    assert_equal "updated", subscription.client_secret
  end

  test "stripe sync! defaults to the subscription's stripe_account" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(stripe_account: "acct_123")
    Pay::Stripe::Subscription.expects(:sync).with("sub_1", stripe_account: "acct_123", customer: pay_subscription.customer)
    pay_subscription.sync!
  end

  test "stripe resume keeps the trialing status returned by Stripe" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(status: "trialing", trial_ends_at: 5.days.from_now, ends_at: 3.days.from_now)
    ::Stripe::SubscriptionService.any_instance.expects(:update).returns(fake_stripe_subscription(id: "sub_1", status: "trialing"))

    pay_subscription.resume

    assert_nil pay_subscription.ends_at
    assert_equal "trialing", pay_subscription.status
  end

  test "stripe retry_failed_payment action required error keeps the Connect account" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(stripe_account: "acct_123")
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1000", status: "requires_confirmation"))
    ::Stripe::PaymentIntentService.any_instance.expects(:confirm).with("pi_1000", {}, {stripe_account: "acct_123"}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1000", status: "requires_action"))

    exception = assert_raises(Pay::ActionRequired) { pay_subscription.retry_failed_payment(payment_intent_id: "pi_1000") }

    assert_equal "acct_123", exception.payment.stripe_account
  end

  test "stripe retry_failed_payment raises a clear error without a default payment method" do
    pay_subscription = pay_subscriptions(:stripe)
    assert_not_nil pay_subscription.customer.default_payment_method
    pay_subscription.customer.payment_methods.update_all(default: false)
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1000", object: "payment_intent", status: "requires_payment_method"))
    ::Stripe::PaymentIntentService.any_instance.expects(:confirm).never

    error = assert_raises(Pay::Stripe::Error) { pay_subscription.retry_failed_payment(payment_intent_id: "pi_1000") }
    assert_match(/no default payment method/, error.message)
  end

  test "stripe sync re-reads from the API when retrying after a stale read" do
    # Simulate the race: the first lookup misses a row another process just created, so create! hits the unique index
    existing = @pay_customer.subscriptions.create!(processor_id: "123", name: "default", processor_plan: "default", status: "active")
    Pay::Stripe::Subscription.stubs(:find_by).returns(nil).then.returns(existing)
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).twice.returns(fake_stripe_subscription)
    Pay::Stripe::Subscription.stubs(:sleep)

    assert_equal existing, Pay::Stripe::Subscription.sync("123")
  end

  test "stripe sync reuses a passed object when retrying" do
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).never
    Pay::Stripe::Subscription.stubs(:create!).raises(ActiveRecord::RecordNotUnique.new("duplicate")).then.returns(pay_subscriptions(:stripe))
    Pay::Stripe::Subscription.stubs(:sleep)

    assert_equal pay_subscriptions(:stripe), Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)
  end

  test "stripe sync raises once retries are exhausted" do
    Pay::Stripe::Subscription.stubs(:create!).raises(ActiveRecord::RecordNotUnique.new("duplicate"))
    Pay::Stripe::Subscription.stubs(:sleep)

    assert_raises(ActiveRecord::RecordNotUnique) { Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription, retries: 1) }
  end

  test "stripe retry_failed_payment confirms on the connected account" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(stripe_account: "acct_123")
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1000", object: "payment_intent", status: "requires_confirmation"))
    ::Stripe::PaymentIntentService.any_instance.expects(:confirm).with("pi_1000", {}, {stripe_account: "acct_123"}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1000", object: "payment_intent", status: "succeeded"))

    pay_subscription.retry_failed_payment(payment_intent_id: "pi_1000")
  end

  test "stripe swap does not forward prorate to Stripe" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(object: fake_stripe_subscription(id: "sub_1").to_hash)
    expects_swap_update(Not(has_key(:prorate)) & has_entry(proration_behavior: "none"))

    pay_subscription.swap("price_new", prorate: false)
  end

  test "stripe swap to a different interval starts the new billing cycle today" do
    pay_subscription = monthly_pay_subscription
    ::Stripe::PriceService.any_instance.expects(:retrieve).with("price_yearly", {}, {}).returns(fake_stripe_price(id: "price_yearly", interval: "year"))
    expects_swap_update(has_entry(billing_cycle_anchor: {type: "now"}))

    pay_subscription.swap("price_yearly")
  end

  test "stripe swap to the same interval keeps the billing cycle" do
    pay_subscription = monthly_pay_subscription
    ::Stripe::PriceService.any_instance.expects(:retrieve).returns(fake_stripe_price(id: "price_monthly", interval: "month"))
    expects_swap_update(Not(has_key(:billing_cycle_anchor)))

    pay_subscription.swap("price_monthly")
  end

  test "stripe swap keeps an explicit billing_cycle_anchor" do
    pay_subscription = monthly_pay_subscription
    ::Stripe::PriceService.any_instance.expects(:retrieve).never
    expects_swap_update(has_entry(billing_cycle_anchor: {type: "unchanged"}))

    pay_subscription.swap("price_yearly", billing_cycle_anchor: "unchanged")
  end

  test "stripe swap during a trial keeps the billing cycle" do
    pay_subscription = monthly_pay_subscription
    pay_subscription.update!(trial_ends_at: 7.days.from_now)
    ::Stripe::PriceService.any_instance.expects(:retrieve).never
    expects_swap_update(Not(has_key(:billing_cycle_anchor)))

    pay_subscription.swap("price_yearly")
  end

  test "stripe pause wraps Stripe errors in Pay::Stripe::Error" do
    ::Stripe::SubscriptionService.any_instance.stubs(:update).raises(::Stripe::InvalidRequestError.new("No such subscription", "id"))
    error = assert_raises(Pay::Stripe::Error) { pay_subscriptions(:stripe).pause }
    assert_equal "No such subscription", error.message
  end

  test "stripe sync wraps Stripe errors in Pay::Stripe::Error" do
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).raises(::Stripe::InvalidRequestError.new("No such subscription", "id"))
    assert_raises(Pay::Stripe::Error) { Pay::Stripe::Subscription.sync("sub_missing") }
  end

  test "stripe swap merges caller expand with default expand options" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(object: fake_stripe_subscription(id: "sub_1").to_hash)
    expects_swap_update(has_entry(expand: includes("customer", "latest_invoice.payments")))

    pay_subscription.swap("price_new", expand: ["customer"])
  end

  test "stripe swap retrieves a paid invoice's PaymentIntent only once" do
    subscription = pay_subscriptions(:stripe)
    subscription.update!(object: fake_stripe_subscription(id: "sub_1").to_hash)
    invoice = fake_stripe_open_invoice(payment_intent: "pi_paid")
    invoice.status = "paid"
    invoice.payments.first.status = "paid"
    ::Stripe::SubscriptionService.any_instance.expects(:update).returns(fake_stripe_subscription(id: "sub_1", latest_invoice: invoice))
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_paid", status: "succeeded", latest_charge: "ch_paid")
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_paid", {}, {}).once.returns(intent)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(fake_stripe_charge(id: "ch_paid", payment_intent: nil))

    subscription.swap("price_new")

    assert @pay_customer.charges.exists?(processor_id: "ch_paid")
  end

  test "stripe swap syncs local record before raising Pay::ActionRequired" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(object: fake_stripe_subscription(id: "sub_1").to_hash)
    updated_hash = fake_stripe_subscription(id: "sub_1", latest_invoice: fake_stripe_open_invoice(payment_intent: "pi_1")).to_hash
    updated_hash[:items][:data][0][:price][:id] = "price_new"
    updated = ::Stripe::Subscription.construct_from(updated_hash)
    ::Stripe::SubscriptionService.any_instance.expects(:update).returns(updated)
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_1", {}, {}).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "requires_action"))

    assert_raises(Pay::ActionRequired) { pay_subscription.swap("price_new") }
    assert_equal "price_new", pay_subscription.reload.processor_plan
  end

  test "stripe initial sync sets pause_starts_at for void-paused subscriptions" do
    freeze_time
    pay_subscription = Pay::Stripe::Subscription.sync(
      "sub_new_paused",
      object: fake_stripe_subscription(id: "sub_new_paused", pause_collection: {behavior: "void", resumes_at: nil}, current_period_end: 1.day.from_now)
    )
    assert_equal 1.day.from_now, pay_subscription.pause_starts_at
  end

  test "stripe resume clears cancellation as well when void-paused and scheduled to cancel" do
    pay_subscription = pay_subscriptions(:stripe)
    pay_subscription.update!(pause_behavior: "void", pause_starts_at: 1.day.from_now, ends_at: 1.day.from_now)
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(
      "sub_1",
      has_entries(pause_collection: "", cancel_at_period_end: false),
      {}
    ).returns(fake_stripe_subscription(id: "sub_1", status: "active"))

    pay_subscription.resume
    assert_nil pay_subscription.reload.pause_behavior
    assert_nil pay_subscription.ends_at
  end

  private

  # Creates a new Stripe customer with a card and subscribes them through the API
  def subscribe(plan: "default", **options)
    @pay_customer.update(processor_id: nil)
    @pay_customer.update_payment_method "pm_card_visa"
    @pay_customer.subscribe(name: "default", plan: plan, **options)
  end

  # Syncs the subscription and then syncs it again as paused
  def sync_paused_subscription(behavior:, current_period_end:)
    Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription)
    Pay::Stripe::Subscription.sync("123", object: fake_stripe_subscription(pause_collection: {behavior: behavior, resumes_at: nil}, current_period_end: current_period_end))
  end

  # A Pay subscription whose stored Stripe object has a monthly price, like a real subscription item does
  def monthly_pay_subscription
    stripe_subscription = fake_stripe_subscription(id: "sub_1").to_hash
    stripe_subscription[:items][:data][0][:price] = fake_stripe_price(id: "price_monthly", interval: "month").to_hash
    pay_subscriptions(:stripe).tap { |pay_subscription| pay_subscription.update!(object: stripe_subscription) }
  end

  # Expects swap to update sub_1 with params matching the given matcher
  def expects_swap_update(params)
    ::Stripe::SubscriptionService.any_instance.expects(:update).with("sub_1", params, {}).returns(fake_stripe_subscription(id: "sub_1", latest_invoice: fake_stripe_open_invoice(payment_intent: nil)))
  end

  def paused_stripe_subscription
    pay_subscriptions(:stripe).tap { |pay_subscription| pay_subscription.update!(status: "paused") }
  end

  def fake_stripe_open_invoice(payment_intent:)
    payments = if payment_intent
      [{id: "inpay_1", object: "invoice_payment", status: "open", payment: {type: "payment_intent", payment_intent: payment_intent}}]
    else
      []
    end

    ::Stripe::Invoice.construct_from(id: "in_1000", object: "invoice", status: "open", payments: {object: "list", has_more: false, data: payments})
  end
end
