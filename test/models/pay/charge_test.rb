require "test_helper"

class Pay::ChargeTest < ActiveSupport::TestCase
  test "owner" do
    assert_equal users(:stripe), pay_charges(:stripe).owner
  end

  test "a rejected receipt enqueue allows one successful retry" do
    charge = pay_charges(:stripe)
    adapter = Pay.mailer.delivery_job.queue_adapter
    adapter.expects(:enqueue).raises(ActiveJob::EnqueueError.new("Unavailable"))

    assert_raises(ActiveJob::EnqueueError) { charge.send_receipt }
    assert_nil charge.reload.receipt_sent_at

    adapter.unstub(:enqueue)
    assert_enqueued_emails 1 do
      2.times { charge.send_receipt }
    end
    assert_not_nil charge.reload.receipt_sent_at
  end

  test "a queue exception releases the receipt and propagates the original error" do
    charge = pay_charges(:braintree)
    Pay.mailer.delivery_job.queue_adapter.expects(:enqueue).raises(IOError.new("Queue unavailable"))

    error = assert_raises(IOError) { charge.send_receipt }
    assert_equal "Queue unavailable", error.message
    assert_nil charge.reload.receipt_sent_at
  end

  test "processor predicates" do
    assert pay_customers(:stripe).charges.new.stripe?
    refute pay_customers(:braintree).charges.new.stripe?

    assert pay_customers(:braintree).charges.new.braintree?
    refute pay_customers(:stripe).charges.new.braintree?

    assert pay_customers(:paddle_classic).charges.new.paddle_classic?
    refute pay_customers(:stripe).charges.new.paddle_classic?

    assert pay_customers(:fake).charges.new.fake_processor?
    refute pay_customers(:stripe).charges.new.fake_processor?
  end

  test "processor scopes" do
    assert_includes Pay::Charge.stripe, pay_charges(:stripe)
    refute_includes Pay::Charge.stripe, pay_charges(:braintree)
  end

  test "processor predicates can be called from a Ractor" do
    result = in_ractor do
      # Records can't be built inside a Ractor without Rails' ractorize!, so stub the association
      charge = Pay::Charge.allocate
      def charge.customer
        Struct.new(:processor).new("stripe")
      end
      [charge.stripe?, charge.braintree?]
    end

    assert_equal [true, false], result
  end

  test "charge processor ID is unique per Pay::Customer" do
    user = users(:stripe)
    user.payment_processor.charges.create!(amount: 1, processor_id: "1")
    assert_raises ActiveRecord::RecordNotUnique do
      user.payment_processor.charges.create!(amount: 1, processor_id: "1")
    end
  end

  test "#charged_to card" do
    assert_equal "Visa (**** **** **** 4242)", pay_charges(:stripe).charged_to
  end

  test "#charged_to paypal" do
    assert_equal "PayPal (test@example.org)", pay_charges(:braintree).charged_to
  end

  test "#charged_to paypal without email" do
    charge = pay_charges(:braintree)
    charge.update(email: nil)
    assert_equal "PayPal", charge.charged_to
  end

  test "#charged_to paypal preserves stored brand" do
    charge = pay_charges(:braintree)
    charge.update(brand: "PayPal Credit")
    assert_equal "PayPal Credit (test@example.org)", charge.charged_to
  end

  test "#charged_to venmo" do
    charge = Pay::Charge.new(payment_method_type: "venmo", brand: "venmo", username: "@alice")
    assert_equal "Venmo @alice", charge.charged_to
  end

  test "sorted scope orders newest first" do
    customer = users(:stripe).payment_processor
    older = customer.charges.create!(amount: 1, processor_id: "older", created_at: 2.days.ago)
    newer = customer.charges.create!(amount: 1, processor_id: "newer", created_at: 1.day.ago)

    assert_equal [newer, older], customer.charges.where(id: [older, newer]).sorted.to_a
  end

  test "with_active_customer scope" do
    charge = pay_charges(:stripe)
    customer = charge.customer

    assert_includes Pay::Charge.with_active_customer, charge
    customer.update(deleted_at: Time.now)
    refute_includes Pay::Charge.with_active_customer, charge
  end

  test "with_deleted_customer scope" do
    charge = pay_charges(:stripe)
    customer = charge.customer

    refute_includes Pay::Charge.with_deleted_customer, charge
    customer.update(deleted_at: Time.now)

    assert_includes Pay::Charge.with_deleted_customer, charge
  end

  test "refunded" do
    assert Pay::Charge.new(amount: 1_00, amount_refunded: 1_00).refunded?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: 0).refunded?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: nil).refunded?
  end

  test "full_refund" do
    assert Pay::Charge.new(amount: 1_00, amount_refunded: 1_00).full_refund?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: 50).full_refund?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: 0).full_refund?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: nil).full_refund?
  end

  test "partial_refund" do
    assert Pay::Charge.new(amount: 1_00, amount_refunded: 50).partial_refund?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: 1_00).partial_refund?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: 0).partial_refund?
    refute Pay::Charge.new(amount: 1_00, amount_refunded: nil).partial_refund?
  end

  test "amount_with_currency" do
    assert_equal "$0.00", Pay::Charge.new(amount: nil, currency: nil).amount_with_currency
    assert_equal "$123.45", Pay::Charge.new(amount: 123_45, currency: :usd).amount_with_currency
    assert_equal "€123,45", Pay::Charge.new(amount: 123_45, currency: :eur).amount_with_currency
    assert_equal "£123.45", Pay::Charge.new(amount: 123_45, currency: :gbp).amount_with_currency
    assert_equal "¥12,345", Pay::Charge.new(amount: 123_45, currency: :jpy).amount_with_currency
    assert_equal "12.345 ع.د", Pay::Charge.new(amount: 123_45, currency: :iqd).amount_with_currency
    assert_equal "12 345 Ft", Pay::Charge.new(amount: 123_45, currency: :huf).amount_with_currency
  end

  test "amount_refunded_with_currency" do
    assert_equal "$0.00", Pay::Charge.new(amount_refunded: nil, currency: nil).amount_refunded_with_currency
    assert_equal "$123.45", Pay::Charge.new(amount_refunded: 123_45, currency: :usd).amount_refunded_with_currency
    assert_equal "€123,45", Pay::Charge.new(amount_refunded: 123_45, currency: :eur).amount_refunded_with_currency
    assert_equal "£123.45", Pay::Charge.new(amount_refunded: 123_45, currency: :gbp).amount_refunded_with_currency
    assert_equal "¥12,345", Pay::Charge.new(amount_refunded: 123_45, currency: :jpy).amount_refunded_with_currency
    assert_equal "12.345 ع.د", Pay::Charge.new(amount_refunded: 123_45, currency: :iqd).amount_refunded_with_currency
    assert_equal "12 345 Ft", Pay::Charge.new(amount_refunded: 123_45, currency: :huf).amount_refunded_with_currency
  end

  test "renders receipts" do
    charge = pay_charges(:fake)
    assert charge.receipt
  end

  test "renders invoices" do
    charge = pay_charges(:fake)
    assert charge.invoice
  end
end
