require "test_helper"

class Pay::Braintree::Webhooks::SubscriptionChargedSuccessfullyTest < ActiveSupport::TestCase
  setup do
    @event = braintree_event "subscription_charged_successfully"
  end

  test "braintree creates a charge associated with the subscription" do
    pay_customer = pay_customers(:braintree)
    pay_customer.update(processor_id: @event.subscription.transactions.first.customer_details.id)

    pay_subscription = pay_customer.subscriptions.create!(
      processor_id: @event.subscription.id,
      name: "default",
      processor_plan: "some-plan",
      status: "active"
    )

    assert_difference "pay_customer.charges.count" do
      Pay::Braintree::Webhooks::SubscriptionChargedSuccessfully.new.call(@event)
    end

    assert_equal pay_subscription, Pay::Charge.find_by!(processor_id: @event.subscription.transactions.first.id).subscription
  end

  test "a redelivered event doesn't send the receipt again" do
    pay_customer = pay_customers(:braintree)
    pay_customer.update(processor_id: @event.subscription.transactions.first.customer_details.id)
    pay_customer.subscriptions.create!(processor_id: @event.subscription.id, name: "default", processor_plan: "some-plan", status: "active")

    assert_enqueued_jobs 1 do
      2.times { Pay::Braintree::Webhooks::SubscriptionChargedSuccessfully.new.call(@event) }
    end
  end
end
