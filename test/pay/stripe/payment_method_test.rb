require "test_helper"

class Pay::Stripe::PaymentMethodTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:stripe)
  end

  test "Stripe sync returns Pay::PaymentMethod" do
    ::Stripe::CustomerService.any_instance.stubs(:retrieve).returns(::Stripe::Customer.construct_from(invoice_settings: {default_payment_method: nil}))
    pay_payment_method = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method)
    assert pay_payment_method.is_a?(Pay::PaymentMethod)
    refute pay_payment_method.default?
  end

  test "Stripe sync sets default if payment method is default in invoice settings" do
    ::Stripe::CustomerService.any_instance.stubs(:retrieve).returns(::Stripe::Customer.construct_from(invoice_settings: {default_payment_method: "pm_123"}))
    pay_payment_method = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method)
    assert pay_payment_method.default?
  end

  test "Stripe sync skips PaymentMethod without customer" do
    @pay_customer.update!(processor_id: nil)
    pay_payment_method = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method(customer: nil))
    assert_nil pay_payment_method
  end

  test "Stripe sync Link payment method" do
    object = ::Stripe::PaymentMethod.construct_from json_fixture("stripe/payment_methods/link")
    attributes = Pay::Stripe::PaymentMethod.extract_attributes(object)
    assert_equal "link", attributes[:payment_method_type]
    assert_equal "customer@example.org", attributes[:email]
  end

  test "make_default! updates Stripe and syncs database" do
    # Create a default payment method
    pm1 = @pay_customer.payment_methods.create!(
      processor_id: "pm_default",
      payment_method_type: "card",
      default: true
    )

    # Create a second payment method
    pm2 = @pay_customer.payment_methods.create!(
      processor_id: "pm_new",
      payment_method_type: "card",
      default: false
    )

    # Mock Stripe API call
    ::Stripe::CustomerService.any_instance.expects(:update).with(
      @pay_customer.processor_id,
      {invoice_settings: {default_payment_method: "pm_new"}},
      {}
    ).returns(true)

    # Make pm2 the default
    pm2.make_default!

    # Verify database state
    pm1.reload
    pm2.reload
    refute pm1.default?, "Old default should no longer be default"
    assert pm2.default?, "New payment method should be default"
  end

  uses_transaction :test_concurrent_default_payment_methods
  def test_concurrent_default_payment_methods
    skip "Uses PostgreSQL lock inspection" unless Pay::Customer.connection.adapter_name == "PostgreSQL"

    first = @pay_customer.payment_methods.create!(processor_id: "pm_first", payment_method_type: "card")
    second = fake_stripe_payment_method(id: "pm_second")
    ::Stripe::CustomerService.any_instance.expects(:update)

    sync = nil
    Pay::Customer.transaction do
      first.make_default!
      sync = Thread.new do
        Pay::Customer.connection_pool.with_connection do
          Pay::Stripe::PaymentMethod.sync(second.id, object: second, default: true)
        end
      end

      # Commit only once the sync is blocked by this transaction or has already finished.
      Timeout.timeout(5) do
        while sync.alive?
          break if Pay::Customer.connection.select_value("SELECT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid)))")
          sleep 0.01
        end
      end
    end
    sync.value

    assert_equal [second.id], @pay_customer.payment_methods.where(default: true).pluck(:processor_id)
  ensure
    sync&.join
  end

  test "make_default! switches the customer's cached default and can switch back" do
    original = @pay_customer.default_payment_method
    replacement = @pay_customer.payment_methods.create!(processor_id: "pm_new", payment_method_type: "card")
    ::Stripe::CustomerService.any_instance.expects(:update).twice

    replacement.make_default!
    assert_equal replacement, @pay_customer.default_payment_method

    original.make_default!
    assert_equal original, @pay_customer.default_payment_method
  end

  test "sync refreshes a cached default when removing or setting it" do
    original = @pay_customer.default_payment_method
    Pay::Stripe::PaymentMethod.sync(original.processor_id, object: fake_stripe_payment_method(id: original.processor_id), customer: @pay_customer, default: false)
    assert_nil @pay_customer.default_payment_method

    replacement = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method, customer: @pay_customer, default: true)
    assert_equal replacement, @pay_customer.default_payment_method
  end

  test "sync sets exactly one default if the previous default changed after lookup" do
    original = @pay_customer.default_payment_method
    @pay_customer.payment_methods.update_all(default: false)
    @pay_customer.payment_methods.create!(processor_id: "pm_new", payment_method_type: "card", default: true)
    Pay::Stripe::PaymentMethod.stubs(:find_or_initialize_by).returns(original)

    Pay::Stripe::PaymentMethod.sync(original.processor_id, object: fake_stripe_payment_method(id: original.processor_id), customer: @pay_customer, default: true)

    assert_equal [original.id], @pay_customer.payment_methods.where(default: true).pluck(:id)
  end

  test "a retried payment method insert does not leave a duplicate for the customer to autosave" do
    @pay_customer.payment_methods.load
    attempts = 0
    fail_once = -> { raise ActiveRecord::RecordNotUnique if (attempts += 1) == 1 }
    Pay::Stripe::PaymentMethod.before_create(fail_once)

    method = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method, customer: @pay_customer, default: true)
    @pay_customer.update!(stripe_account: "acct_123")
    assert_equal method, @pay_customer.default_payment_method
  ensure
    Pay::Stripe::PaymentMethod.skip_callback(:create, :before, fail_once)
  end

  test "charge uses the current default after another instance changes it" do
    assert_equal "pm_1000", @pay_customer.default_payment_method.processor_id
    Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method, default: true)

    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_123", status: "succeeded", latest_charge: fake_stripe_charge(payment_intent: nil))
    ::Stripe::PaymentIntentService.any_instance.expects(:create).with(has_entry(payment_method: "pm_123"), {}).returns(intent)
    @pay_customer.charge(19_00)
  end

  test "charge respects an explicitly selected payment method" do
    intent = ::Stripe::PaymentIntent.construct_from(id: "pi_123", status: "succeeded", latest_charge: fake_stripe_charge(payment_intent: nil))
    ::Stripe::PaymentIntentService.any_instance.expects(:create).with(has_entry(payment_method: "pm_selected"), {}).returns(intent)
    @pay_customer.charge(19_00, payment_method: "pm_selected")
  end

  test "make_default! returns early if already default" do
    ::Stripe::CustomerService.any_instance.expects(:update).never

    @pay_customer.default_payment_method.make_default!
  end

  test "reselecting one of two defaults repairs the customer's payment methods" do
    selected = @pay_customer.default_payment_method
    @pay_customer.payment_methods.create!(processor_id: "pm_duplicate", payment_method_type: "card", default: true)
    ::Stripe::CustomerService.any_instance.expects(:update).with(
      @pay_customer.processor_id, {invoice_settings: {default_payment_method: selected.processor_id}}, {}
    )

    selected.make_default!

    assert_equal [selected.id], @pay_customer.payment_methods.where(default: true).ids
  end

  test "make_default! handles multiple payment methods correctly" do
    # Create three payment methods
    pm1 = @pay_customer.payment_methods.create!(processor_id: "pm_1", payment_method_type: "card", default: true)
    pm2 = @pay_customer.payment_methods.create!(processor_id: "pm_2", payment_method_type: "card", default: false)
    pm3 = @pay_customer.payment_methods.create!(processor_id: "pm_3", payment_method_type: "card", default: false)

    # Mock Stripe API call
    ::Stripe::CustomerService.any_instance.stubs(:update).returns(true)

    # Make pm3 the default
    pm3.make_default!

    # Verify all states
    pm1.reload
    pm2.reload
    pm3.reload
    refute pm1.default?
    refute pm2.default?
    assert pm3.default?
  end

  test "Stripe sync records the customer's stripe_account when none is given" do
    @pay_customer.update!(stripe_account: "acct_123")
    ::Stripe::CustomerService.any_instance.stubs(:retrieve).returns(::Stripe::Customer.construct_from(invoice_settings: {default_payment_method: nil}))
    pay_payment_method = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method)
    assert_equal "acct_123", pay_payment_method.stripe_account
  end

  test "Stripe sync_payment_intent passes the stripe_account through" do
    payment_intent = ::Stripe::PaymentIntent.construct_from(id: "pi_123", object: "payment_intent", payment_method: fake_stripe_payment_method)
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_123", {expand: ["payment_method"]}, {stripe_account: "acct_123"}).returns(payment_intent)
    Pay::Stripe::PaymentMethod.expects(:sync).with("pm_123", object: payment_intent.payment_method, stripe_account: "acct_123", customer: nil)
    Pay::Stripe::PaymentMethod.sync_payment_intent("pi_123", stripe_account: "acct_123")
  end

  test "Stripe detach uses the connected account" do
    payment_method = pay_payment_methods(:stripe)
    payment_method.customer.update!(stripe_account: "acct_123")
    ::Stripe::PaymentMethodService.any_instance.expects(:detach).with("pm_1000", {}, {stripe_account: "acct_123"})

    payment_method.detach
  end

  test "Stripe sync skips customer api_record lookup when default is given" do
    Pay::Stripe::Customer.any_instance.expects(:api_record).never
    pay_payment_method = Pay::Stripe::PaymentMethod.sync("pm_123", object: fake_stripe_payment_method, default: true)
    assert pay_payment_method.default?
  end
end
