require "test_helper"

class Pay::Stripe::CustomerTest < ActiveSupport::TestCase
  setup do
    @user = users(:stripe)
    @pay_customer = @user.payment_processor
    @pay_customer.update(processor_id: nil)
  end

  test "stripe creates customer and assigns processor_id" do
    assert_nil @pay_customer.processor_id
    @pay_customer.api_record
    assert_not_nil @pay_customer.processor_id
  end

  test "stripe creates customer when no processor id" do
    assert_nil @pay_customer.processor_id
    @pay_customer.update_payment_method "pm_card_visa"
    @pay_customer.api_record
    assert_not_nil @pay_customer.processor_id
    assert_equal "card", @pay_customer.default_payment_method.payment_method_type
    assert_equal "Visa", @pay_customer.default_payment_method.brand
    assert_equal "4242", @pay_customer.default_payment_method.last4
  end

  test "stripe can create a charge" do
    @pay_customer.update_payment_method "pm_card_visa"
    charge = @pay_customer.charge(2900)
    assert_equal Pay::Stripe::Charge, charge.class
    assert_equal 2900, charge.amount
  end

  test "stripe charge keeps the latest charge expansions alongside custom expansions" do
    @pay_customer.update!(processor_id: "cus_1234")
    charge = fake_stripe_charge(payment_intent: nil)
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "succeeded", latest_charge: charge)
    expansions = %w[payment_method latest_charge.balance_transaction latest_charge.payment_intent latest_charge.refunds.data.balance_transaction]
    ::Stripe::PaymentIntentService.any_instance.expects(:create).with { |args, _| args[:expand].sort == expansions.sort }.returns(intent)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).never

    result = @pay_customer.charge(19_00, expand: %w[payment_method latest_charge.payment_intent])

    assert_equal charge.id, result.processor_id
    assert_predicate result, :persisted?
  end

  test "stripe charge merges string-keyed expansions without changing the caller's options" do
    @pay_customer.update!(processor_id: "cus_1234")
    options = {"expand" => ["payment_method"].freeze}.freeze
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "succeeded", latest_charge: fake_stripe_charge(payment_intent: nil))
    ::Stripe::PaymentIntentService.any_instance.expects(:create).with { |args, _|
      !args.key?("expand") && args[:expand].include?("payment_method") && args[:expand].include?("latest_charge.payment_intent")
    }.returns(intent)

    assert_predicate @pay_customer.charge(19_00, options), :persisted?
  end

  test "stripe charge retrieves an unexpanded charge on the connected account" do
    @pay_customer.update!(processor_id: "cus_1234", stripe_account: "acct_123")
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "succeeded", latest_charge: "ch_123")
    ::Stripe::PaymentIntentService.any_instance.expects(:create).returns(intent)
    ::Stripe::ChargeService.any_instance.expects(:retrieve).with("ch_123", {expand: Pay::Stripe::Charge::EXPAND}, {stripe_account: "acct_123"}).returns(fake_stripe_charge(payment_intent: nil))

    assert_equal "ch_123", @pay_customer.charge(19_00).processor_id
  end

  test "stripe charge identifies the payment intent when no charge is available" do
    @pay_customer.update!(processor_id: "cus_1234")
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "requires_confirmation", latest_charge: nil)
    ::Stripe::PaymentIntentService.any_instance.expects(:create).returns(intent)

    error = assert_raises(Pay::Stripe::Error) { @pay_customer.charge(19_00, confirm: false) }
    assert_includes error.message, intent.id
  end

  test "stripe handles card declined" do
    assert_raises(Pay::Stripe::Error) do
      @pay_customer.update_payment_method "pm_card_chargeDeclined"
    end
  end

  test "stripe raises action required error when SCA required" do
    exception = assert_raises(Pay::ActionRequired) do
      @pay_customer.update_payment_method "pm_card_authenticationRequired"
      @pay_customer.charge(2900)
    end
    assert_equal "This payment attempt failed because additional action is required before it can be completed.",
      exception.message
  end

  test "stripe action required error keeps the Connect account for the confirmation page" do
    @pay_customer.update!(processor_id: "cus_1234", stripe_account: "acct_123")
    ::Stripe::PaymentIntentService.any_instance.expects(:create).returns(::Stripe::PaymentIntent.construct_from(id: "pi_1", status: "requires_action"))

    exception = assert_raises(Pay::ActionRequired) { @pay_customer.charge(2900) }

    assert_equal "acct_123", exception.payment.stripe_account
  end

  test "stripe can create a subscription" do
    travel_to_cassette do
      # We select the subscription by newest created_at, so we want to make sure existing subscriptions are in the past
      @pay_customer.subscriptions.update_all(created_at: 1.hour.ago)

      @pay_customer.update_payment_method "pm_card_visa"
      pay_subscription = @pay_customer.subscribe(name: "default", plan: "small-monthly")

      assert @pay_customer.subscribed?
      assert_equal pay_subscription, @pay_customer.subscription
    end
  end

  test "stripe subscribe also saves initial charge" do
    assert_difference "@pay_customer.charges.count" do
      @pay_customer.update_payment_method "pm_card_visa"
      @pay_customer.subscribe(name: "default", plan: "small-monthly")
    end

    assert @pay_customer.subscribed?
    assert_equal "Visa", @pay_customer.charges.last.brand
  end

  test "stripe fails when subscribing with no payment method" do
    exception = assert_raises(Pay::Stripe::Error) do
      @pay_customer.subscribe(name: "default", plan: "small-monthly")
    end
    assert_match "This customer has no attached payment source or default payment method.", exception.message
  end

  test "stripe fails when subscribing with SCA card" do
    exception = assert_raises(Pay::ActionRequired) do
      @pay_customer.update_payment_method "pm_card_authenticationRequired"
      @pay_customer.subscribe(name: "default", plan: "small-monthly")
    end

    assert_equal "This payment attempt failed because additional action is required before it can be completed.",
      exception.message
  end

  test "stripe can update card" do
    @pay_customer.update_payment_method "pm_card_visa"

    assert_equal "card", @pay_customer.default_payment_method.payment_method_type
    assert_equal "Visa", @pay_customer.default_payment_method.brand

    @pay_customer.update_payment_method "pm_card_discover"
    assert_equal "Discover", @pay_customer.default_payment_method.brand
  end

  test "stripe can create an invoice" do
    @pay_customer.update_payment_method "pm_card_visa"

    ::Stripe::InvoiceItem.create(
      customer: @pay_customer.processor_id,
      amount: 1000,
      currency: "usd",
      description: "One-time setup fee"
    )

    assert_equal 1000, @pay_customer.invoice!(pending_invoice_items_behavior: :include).total
  end

  test "stripe creates with no card" do
    # Clear out any fixtures
    @pay_customer.payment_methods.destroy_all

    @pay_customer.api_record
    assert_equal @pay_customer.processor, "stripe"
    assert_not_nil @pay_customer.processor_id
    assert_nil @pay_customer.default_payment_method
  end

  test "stripe email updates on change" do
    # Must already have a processor ID
    @pay_customer.api_record # Sets customer ID
    assert_enqueued_with(job: Pay::CustomerSyncJob, args: [@pay_customer.id]) do
      @user.update(email: "mynewemail@example.org")
    end
  end

  test "stripe handles exception when creating a subscription" do
    exception = assert_raises(Pay::Stripe::Error) { @pay_customer.subscribe plan: "invalid" }
    assert_match "No such price: 'invalid'", exception.message
  end

  test "stripe handles exception when updating a card" do
    exception = assert_raises(Pay::Stripe::Error) { @pay_customer.update_payment_method("abcd") }
    assert_match "No such PaymentMethod: 'abcd'", exception.message
  end

  test "stripe handles coupons" do
    @pay_customer.update_payment_method "pm_card_visa"
    subscription = @pay_customer.subscribe(plan: "small-monthly", discounts: [{coupon: "10OFF"}])
    assert_equal "10OFF", subscription.stripe_object.discounts.first.source.coupon
  end

  test "stripe trial period options" do
    travel_to_cassette do
      @pay_customer.update_payment_method "pm_card_visa"
      subscription = @pay_customer.subscribe(plan: "small-monthly", trial_period_days: 15)
      assert_equal "trialing", subscription.status
      assert_not_nil subscription.trial_ends_at
      assert subscription.trial_ends_at > 14.days.from_now
    end
  end

  test "stripe can create setup intent" do
    assert_nothing_raised do
      @pay_customer.create_setup_intent
    end
  end

  test "stripe can pass shipping information to charge" do
    @pay_customer.update_payment_method "pm_card_visa"
    charge = @pay_customer.charge(25_00, shipping: {
      name: "Recipient",
      address: {
        line1: "One Infinite Loop",
        city: "Cupertino",
        state: "CA"
      }
    })

    assert_equal "Cupertino", charge.api_record.shipping.address.city
  end

  test "stripe allows subscription quantities" do
    @pay_customer.update_payment_method "pm_card_visa"
    subscription = @pay_customer.subscribe(plan: "small-monthly", quantity: 10)
    assert_equal 10, subscription.api_record.quantity
    assert_equal 10, subscription.quantity
  end

  test "stripe card is automatically updated on subscribe" do
    assert_nil @pay_customer.data
    @pay_customer.update_payment_method "pm_card_amex"
    @pay_customer.subscribe
    assert_equal "card", @pay_customer.default_payment_method.payment_method_type
  end

  test "stripe subscription and one time charge" do
    @pay_customer.update_payment_method "pm_card_visa"
    @pay_customer.subscribe(
      name: "default",
      plan: "default",
      add_invoice_items: [
        {price: "price_1ILVZaKXBGcbgpbZQ26kgXWG"} # T-Shirt $15
      ]
    )

    invoice = Pay::Subscription.last.api_record.latest_invoice
    assert_equal 25_00, invoice.total
    assert_not_nil invoice.lines.data.find { |l| l.pricing.price_details.price == "default" }
    assert_not_nil invoice.lines.data.find { |l| l.pricing.price_details.price == "price_1ILVZaKXBGcbgpbZQ26kgXWG" }
  end

  test "stripe prices api" do
    price_id = "price_1JNJJkKXBGcbgpbZuOiH3XJK"
    @pay_customer.update_payment_method "pm_card_visa"
    pay_subscription = @pay_customer.subscribe plan: price_id
    assert_equal price_id, pay_subscription.processor_plan
  end

  test "stripe saves currency on charge" do
    @pay_customer.update_payment_method "pm_card_visa"
    charge = @pay_customer.charge(29_00)
    assert_equal "usd", charge.currency
  end

  # Payment method types Stripe lets the test API create directly, with the params to create one and the
  # details Pay should record from it. au_becs_debit, bacs_debit, card_present and interac_present can't be
  # created this way, so they aren't covered.
  STRIPE_PAYMENT_METHOD_TYPES = {
    "acss_debit" => [{acss_debit: {account_number: "000123456789", institution_number: "000", transit_number: "11000"}, billing_details: {email: "test@example.org", name: "Test User"}}, {bank: "STRIPE TEST BANK", last4: "6789"}],
    "afterpay_clearpay" => [{billing_details: {address: {line1: "1 Fake Street", city: "Cupertino", state: "CA", country: "US", postal_code: "95102"}, email: "test@example.org", name: "Test User"}}, {}],
    "alipay" => [{}, {}],
    "bancontact" => [{billing_details: {name: "Test User"}}, {}],
    "boleto" => [{boleto: {tax_id: "000.000.000-00"}, billing_details: {email: "test@example.org", name: "Test User", address: {line1: "1 Fake Street", city: "Salvador", state: "BA", country: "BR", postal_code: "41940-340"}}}, {}],
    "eps" => [{eps: {bank: "bank_austria"}, billing_details: {name: "Test User"}}, {bank: "bank_austria"}],
    "fpx" => [{fpx: {bank: "affin_bank"}}, {bank: "affin_bank"}],
    "giropay" => [{billing_details: {name: "Test User"}}, {}],
    "grabpay" => [{}, {}],
    "ideal" => [{ideal: {bank: "abn_amro"}}, {bank: "abn_amro"}],
    "oxxo" => [{billing_details: {email: "test@example.org", name: "Test User"}}, {}],
    "p24" => [{p24: {bank: "ing"}, billing_details: {email: "test@example.org"}}, {bank: "ing"}],
    "sepa_debit" => [{sepa_debit: {iban: "DK5000400440116243"}, billing_details: {email: "test@example.org", name: "Test User"}}, {last4: "6243"}],
    "sofort" => [{sofort: {country: "DE"}}, {}],
    "wechat_pay" => [{}, {}]
  }

  STRIPE_PAYMENT_METHOD_TYPES.each do |type, (params, expected)|
    test "stripe saves #{type}" do
      payment_method = Stripe::PaymentMethod.create(type: type, **params)
      @pay_customer.save_payment_method(payment_method, default: true)

      assert_equal type, @pay_customer.default_payment_method.payment_method_type
      expected.each do |attribute, value|
        assert_equal value, @pay_customer.default_payment_method.public_send(attribute), attribute
      end
    end
  end

  test "stripe customer attributes proc" do
    original_value = User.pay_stripe_customer_attributes

    pay_customer = pay_customers(:stripe)
    attributes = {metadata: {foo: :bar}}

    User.pay_stripe_customer_attributes = ->(pay_customer) { attributes }
    assert attributes <= pay_customer.api_record_attributes
  ensure
    User.pay_stripe_customer_attributes = original_value
  end

  test "stripe customer attributes symbol" do
    original_value = User.pay_stripe_customer_attributes
    pay_customer = pay_customers(:stripe)

    User.pay_stripe_customer_attributes = :stripe_attributes
    expected_value = pay_customer.owner.stripe_attributes(pay_customer)
    assert expected_value <= pay_customer.api_record_attributes
  ensure
    User.pay_stripe_customer_attributes = original_value
  end

  test "stripe can authorize a charge" do
    @pay_customer.update_payment_method "pm_card_visa"
    charge = @pay_customer.authorize(29_00)
    assert_equal Pay::Stripe::Charge, charge.class
    assert_equal 0, charge.amount_captured
  end

  test "stripe sync_subscriptions" do
    @pay_customer.processor_id = "test_id"
    subscriptions = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [])
    ::Stripe::SubscriptionService.any_instance.expects(:list).with({customer: @pay_customer.processor_id, limit: 100}, {}).returns(subscriptions)
    assert_equal [], @pay_customer.sync_subscriptions
  end

  test "stripe sync_subscriptions skips the API when processor_id is blank" do
    @pay_customer.processor_id = nil
    ::Stripe::SubscriptionService.any_instance.expects(:list).never
    assert_equal [], @pay_customer.sync_subscriptions
  end

  test "stripe sync_subscriptions passes the stripe_account through" do
    @pay_customer.update!(processor_id: "cus_1234", stripe_account: "acct_123")
    subscriptions = ::Stripe::ListObject.construct_from(object: "list", has_more: false, data: [{id: "sub_1", object: "subscription"}])
    ::Stripe::SubscriptionService.any_instance.expects(:list).with({customer: "cus_1234", limit: 100}, {stripe_account: "acct_123"}).returns(subscriptions)
    Pay::Stripe::Subscription.expects(:sync).with("sub_1", stripe_account: "acct_123", customer: @pay_customer)
    @pay_customer.sync_subscriptions
  end

  test "stripe create_meter_event sends the request to the connected account" do
    @pay_customer.update!(processor_id: "cus_1234", stripe_account: "acct_123")
    ::Stripe::Billing::MeterEventService.any_instance.expects(:create).with({event_name: :api_request, payload: {stripe_customer_id: "cus_1234", value: 1}}, {stripe_account: "acct_123"})
    @pay_customer.create_meter_event(:api_request, payload: {value: 1})
  end

  test "stripe terminal_charge creates a card_present payment intent for manual capture" do
    @pay_customer.update!(processor_id: "cus_1234")
    ::Stripe::PaymentIntentService.any_instance.expects(:create).with(has_entries(amount: 10_00, customer: "cus_1234", allowed_payment_method_types: ["card_present"], capture_method: "manual"), {})
    @pay_customer.terminal_charge(10_00)
  end

  test "stripe retry_past_due_subscriptions! pays open invoices of past_due subscriptions" do
    @pay_customer.update!(processor_id: "cus_1234")
    pay_subscriptions(:stripe).update!(status: :past_due)
    ::Stripe::InvoiceService.any_instance.expects(:list).with({subscription: "sub_1", status: :open}, {}).returns(::Stripe::ListObject.construct_from(object: "list", has_more: false, data: []))

    @pay_customer.retry_past_due_subscriptions!
  end

  test "stripe checkout wraps Stripe errors in Pay::Stripe::Error" do
    @pay_customer.update!(processor_id: "cus_1234")
    ::Stripe::Checkout::SessionService.any_instance.stubs(:create).raises(::Stripe::InvalidRequestError.new("Invalid price", "line_items"))
    assert_raises(Pay::Stripe::Error) { @pay_customer.checkout(mode: "payment", line_items: "price_missing") }
  end

  test "stripe api_record does not reload when processor_id is already set" do
    @pay_customer.update!(processor_id: "cus_1234")
    @pay_customer.data = {"unsaved" => true}
    ::Stripe::CustomerService.any_instance.expects(:retrieve).with("cus_1234", {expand: ["tax", "invoice_credit_balance"]}, {}).returns(::Stripe::Customer.construct_from(id: "cus_1234"))

    assert_equal "cus_1234", @pay_customer.api_record.id
    assert_equal({"unsaved" => true}, @pay_customer.data)
  end

  test "stripe api_record retrieves without creating if processor_id is set before acquiring the lock" do
    @pay_customer.update!(processor_id: nil)
    Pay::Customer.where(id: @pay_customer.id).update_all(processor_id: "cus_race")

    ::Stripe::CustomerService.any_instance.expects(:create).never
    ::Stripe::CustomerService.any_instance.expects(:retrieve).with("cus_race", {expand: ["tax", "invoice_credit_balance"]}, {}).returns(::Stripe::Customer.construct_from(id: "cus_race"))

    assert_equal "cus_race", @pay_customer.api_record.id
  end
end
