require "test_helper"

class Pay::Stripe::Webhooks::SubscriptionUpdatedTest < ActiveSupport::TestCase
  setup do
    @event = stripe_event("subscription.updated")
    @pay_customer = pay_customers(:stripe)
    @pay_customer.update(processor_id: @event.data.object.customer)
  end

  teardown do
    Pay::Stripe.apply_payment_method_to_subscriptions = nil
  end

  test "nothing happens if a owner can't be found" do
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns stripe_subscription_from_event
    Pay::Subscription.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
  end

  test "subscription is updated" do
    subscription = create_stripe_subscription(processor_id: @event.data.object.id)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns stripe_subscription_from_event(quantity: 2, ended_at: nil, cancel_at: nil)

    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)

    subscription.reload
    assert_equal 2, subscription.quantity
    assert_equal "FFBEGINNER_00000000000000", subscription.processor_plan
    assert_equal Time.at(@event.data.object.trial_end), subscription.trial_ends_at
    assert_nil subscription.ends_at
  end

  test "subscription is updated with cancel_at_period_end = true and on_trial? = false" do
    subscription = create_stripe_subscription(processor_id: @event.data.object.id)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns stripe_subscription_from_event(cancel_at_period_end: true, ended_at: nil, cancel_at: nil)
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
    assert_equal Time.at(@event.data.object.items.first.current_period_end), subscription.reload.ends_at
  end

  test "subscription is updated with cancel_at_period_end = true and on_trial? = true" do
    subscription = create_stripe_subscription(processor_id: @event.data.object.id)
    trial_end = 3.days.from_now.beginning_of_day
    data = @event.data.object.to_hash.merge(
      cancel_at_period_end: true,
      ended_at: nil,
      trial_end: trial_end.to_i,
      cancel_at: nil
    )
    data[:items][:data][0][:current_period_end] = trial_end.to_i
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns ::Stripe::Subscription.construct_from(data)
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
    assert_equal 3.days.from_now.beginning_of_day, subscription.reload.ends_at
  end

  test "ended subscription sets end to ended_at" do
    subscription = create_stripe_subscription(processor_id: @event.data.object.id)
    sub_end = 3.days.ago.beginning_of_day
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns stripe_subscription_from_event(cancel_at_period_end: false, ended_at: sub_end.to_i)

    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
    assert_equal sub_end, subscription.reload.ends_at
  end

  test "subscription is updated with cancel_at set" do
    subscription = create_stripe_subscription(processor_id: @event.data.object.id)
    sub_cancel = 3.days.ago.beginning_of_day
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns stripe_subscription_from_event(ended_at: nil, cancel_at: sub_cancel.to_i)

    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
    assert_equal sub_cancel, subscription.reload.ends_at
  end

  test "subscription was canceled, now renewed" do
    subscription = create_stripe_subscription(processor_id: @event.data.object.id, ends_at: Time.now)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns stripe_subscription_from_event(cancel_at_period_end: false, ended_at: nil, cancel_at: nil)

    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
    assert_nil subscription.reload.ends_at
  end

  test "keeps the payment method invoices are paid with when payment methods apply to subscriptions" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    create_stripe_subscription(processor_id: @event.data.object.id)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns active_subscription(payment_settings: {save_default_payment_method: "off"})
    ::Stripe::SubscriptionService.any_instance.expects(:update).with(@event.data.object.id, {payment_settings: {save_default_payment_method: "on_subscription"}}, {}).once
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
  end

  test "doesn't update subscriptions that already keep the payment method" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    create_stripe_subscription(processor_id: @event.data.object.id)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns active_subscription(payment_settings: {save_default_payment_method: "on_subscription"})
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
  end

  test "waits until an incomplete subscription starts to keep the payment method" do
    Pay::Stripe.apply_payment_method_to_subscriptions = true
    create_stripe_subscription(processor_id: @event.data.object.id)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns active_subscription(status: "incomplete")
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
  end

  test "doesn't change payment settings by default" do
    create_stripe_subscription(processor_id: @event.data.object.id)
    ::Stripe::SubscriptionService.any_instance.stubs(:retrieve).returns active_subscription
    ::Stripe::SubscriptionService.any_instance.expects(:update).never
    Pay::Stripe::Webhooks::SubscriptionUpdated.new.call(@event)
  end

  private

  def active_subscription(**values)
    stripe_subscription_from_event(**values.reverse_merge(status: "active", collection_method: "charge_automatically", ended_at: nil, cancel_at: nil))
  end

  def stripe_subscription_from_event(**values)
    values.reverse_merge!(@event.data.object.to_hash)
    ::Stripe::Subscription.construct_from(values)
  end
end
