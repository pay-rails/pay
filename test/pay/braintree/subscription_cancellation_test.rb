require "test_helper"

# These stub the gateway, because Braintree's sandbox can't be made to reject a cancellation
class Pay::Braintree::SubscriptionCancellationTest < ActiveSupport::TestCase
  test "braintree cancel_now! on grace period cancels immediately" do
    pay_subscription = pay_subscriptions(:braintree)
    pay_subscription.update!(ends_at: 1.week.from_now)
    assert pay_subscription.on_grace_period?

    stub_braintree_cancel(pay_subscription, stub(success?: true, subscription: braintree_subscription(status: "Canceled")))

    pay_subscription.cancel_now!

    assert_equal "canceled", pay_subscription.status
    assert pay_subscription.ended?
    refute pay_subscription.active?
  end

  test "braintree cancel_now! raises when Braintree rejects the cancellation" do
    pay_subscription = pay_subscriptions(:braintree)
    stub_braintree_cancel(pay_subscription, braintree_error("Cancellation rejected"))
    ::Braintree::SubscriptionGateway.any_instance.expects(:find).returns(braintree_subscription(status: "Active"))

    error = assert_raises(Pay::Braintree::Error) { pay_subscription.cancel_now! }

    assert_equal "Cancellation rejected", error.message
    assert pay_subscription.active?
  end

  test "braintree cancel_now! syncs a subscription Braintree already canceled" do
    pay_subscription = pay_subscriptions(:braintree)
    stub_braintree_cancel(pay_subscription, braintree_error("Subscription has already been canceled."))
    ::Braintree::SubscriptionGateway.any_instance.expects(:find).returns(braintree_subscription(status: "Canceled"))

    pay_subscription.cancel_now!

    assert_equal "canceled", pay_subscription.status
    assert pay_subscription.ended?
  end

  test "braintree cancel raises when Braintree rejects the update" do
    pay_subscription = pay_subscriptions(:braintree)
    ::Braintree::PaymentMethodGateway.any_instance.stubs(:find).returns(stub(customer_id: pay_subscription.customer.processor_id, default?: true))
    Pay::Braintree::Customer.any_instance.stubs(:save_payment_method)
    ::Braintree::SubscriptionGateway.any_instance.stubs(:find).returns(braintree_subscription(status: "Active"))
    ::Braintree::SubscriptionGateway.any_instance.expects(:update).returns(braintree_error("Update rejected"))

    error = assert_raises(Pay::Braintree::Error) { pay_subscription.cancel }

    assert_equal "Update rejected", error.message
    refute pay_subscription.canceled?
  end

  %w[past_due pending].each do |status|
    test "deleting a user cancels a #{status} braintree subscription" do
      pay_subscription = pay_subscriptions(:braintree)
      pay_subscription.update!(status: status)
      stub_braintree_cancel(pay_subscription, stub(success?: true, subscription: braintree_subscription(status: "Canceled")))

      users(:braintree).destroy!

      assert_equal "canceled", pay_subscription.reload.status
    end
  end

  test "deleting a user skips an expired braintree subscription" do
    pay_subscriptions(:braintree).update!(status: "expired")
    ::Braintree::SubscriptionGateway.any_instance.expects(:cancel).never

    users(:braintree).destroy!
  end

  private

  def stub_braintree_cancel(pay_subscription, result)
    ::Braintree::PaymentMethodGateway.any_instance.stubs(:find).returns(stub(customer_id: pay_subscription.customer.processor_id, default?: true))
    Pay::Braintree::Customer.any_instance.stubs(:save_payment_method)
    ::Braintree::SubscriptionGateway.any_instance.expects(:cancel).with(pay_subscription.processor_id).returns(result)
  end

  def braintree_error(message)
    ::Braintree::ErrorResult.new(nil, {message: message, errors: {errors: []}})
  end

  def braintree_subscription(status:)
    stub(
      id: pay_subscriptions(:braintree).processor_id,
      status: status,
      plan_id: "default",
      payment_method_token: "token",
      created_at: 1.month.ago,
      updated_at: 1.minute.ago,
      billing_period_start_date: 3.weeks.ago.to_date,
      billing_period_end_date: 1.week.from_now.to_date,
      current_billing_cycle: 1,
      number_of_billing_cycles: nil,
      trial_period: false
    )
  end
end
