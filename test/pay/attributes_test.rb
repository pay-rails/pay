require "test_helper"

class Pay::AttributesTest < ActiveSupport::TestCase
  test "set payment processor" do
    user = users(:none)
    refute user.payment_processor

    assert_difference "Pay::Customer.count" do
      user.set_payment_processor :stripe
    end

    assert user.payment_processor
  end

  test "set payment processor types" do
    user = users(:none)
    refute user.payment_processor

    assert_equal Pay::FakeProcessor::Customer, user.set_payment_processor(:fake_processor, allow_fake: true).class
    assert_equal Pay::LemonSqueezy::Customer, user.set_payment_processor(:lemon_squeezy).class
    assert_equal Pay::PaddleBilling::Customer, user.set_payment_processor(:paddle_billing).class
    assert_equal Pay::PaddleClassic::Customer, user.set_payment_processor(:paddle_classic).class
    assert_equal Pay::Stripe::Customer, user.set_payment_processor(:stripe).class
  end

  test "set payment processor rejects fake processor name variants without allow_fake" do
    user = users(:none)

    ["fake_processor", :fake_processor, "FakeProcessor", "fake_processors", "fake_Processor", "a.fake_processor"].each do |name|
      assert_raises(Pay::Error) { user.set_payment_processor(name) }
      assert_raises(Pay::Error) { user.add_payment_processor(name) }
    end
    assert_empty user.pay_customers
  end

  test "set payment processor stores the canonical processor name" do
    user = users(:none)
    assert_equal "fake_processor", user.set_payment_processor("FakeProcessor", allow_fake: true).processor
    assert_equal "paddle_billing", user.add_payment_processor("PaddleBilling").processor
  end

  test "set payment processor ignores type in attributes" do
    user = users(:none)
    assert_equal Pay::Stripe::Customer, user.set_payment_processor(:stripe, "type" => "Pay::Stripe::Customer", :type => "Pay::FakeProcessor::Customer").class
    assert_equal Pay::Stripe::Customer, user.set_payment_processor(:stripe, attributes: {type: "Pay::FakeProcessor::Customer"}).class
  end

  test "set payment processor with previously deleted processor" do
    user = users(:deleted_customer)
    assert user.pay_customers.last.deleted_at?
    refute user.payment_processor

    assert_difference "Pay::Customer.where(processor: :stripe).count" do
      user.set_payment_processor :stripe
    end

    assert user.payment_processor
  end

  test "deleting user doesn't remove pay customers" do
    user = users(:stripe)
    object = stripe_event("subscription.deleted").data.object
    ::Stripe::SubscriptionService.any_instance.stubs(:cancel).returns(object)
    assert_no_difference "Pay::Customer.count" do
      user.destroy
    end
  end

  test "deleting user cancels subscriptions" do
    user = users(:stripe)
    object = stripe_event("subscription.deleted").data.object
    ::Stripe::SubscriptionService.any_instance.stubs(:cancel).returns(object)
    assert user.payment_processor.subscription.active?
    user.destroy
    refute user.payment_processor.subscription.active?
  end

  test "deleting user ignores canceled subscriptions" do
    user = users(:stripe)
    object = stripe_event("subscription.deleted").data.object
    ::Stripe::SubscriptionService.any_instance.stubs(:cancel).returns(object)
    user.payment_processor.subscription.cancel_now!
    refute user.payment_processor.subscription.active?
    user.destroy
  end

  test "deleting a user cancels Stripe subscriptions that can resume billing without granting access" do
    customer = pay_customers(:stripe)
    subscriptions = [pay_subscriptions(:stripe)]
    subscriptions.first.update!(pause_behavior: "void", pause_starts_at: 1.day.ago, pause_resumes_at: 1.day.from_now)
    %w[past_due unpaid paused incomplete].each do |status|
      subscriptions << create_stripe_subscription(processor_id: "sub_#{status}", status: status)
    end

    assert_empty customer.subscriptions.active
    subscriptions.each do |subscription|
      ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(subscription.processor_id, anything, {})
        .returns(stripe_event("subscription.deleted").data.object)
    end

    customer.owner.destroy!

    subscriptions.each do |subscription|
      assert_equal "canceled", subscription.reload.status
      assert subscription.ended?
    end
  end

  test "deleting a user skips terminal and already ended Stripe subscriptions" do
    pay_subscriptions(:stripe).update!(status: "canceled")
    create_stripe_subscription(processor_id: "sub_expired", status: "incomplete_expired")
    create_stripe_subscription(processor_id: "sub_ended", ends_at: 1.day.ago)
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).never

    users(:stripe).destroy!
  end

  test "deleting a user cancels a scheduled Stripe cancellation immediately and leaves other owners alone" do
    subscription = pay_subscriptions(:stripe)
    subscription.update!(ends_at: 1.week.from_now, stripe_account: "acct_123")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(subscription.processor_id, anything, {stripe_account: "acct_123"})
      .returns(stripe_event("subscription.deleted").data.object)

    users(:stripe).destroy!

    assert subscription.reload.ended?
    assert pay_subscriptions(:stripe_with_items).reload.active?
  end

  test "deleting a user cancels paused and past due Paddle Billing subscriptions" do
    subscription = pay_subscriptions(:paddle_billing)
    ::Paddle::Subscription.expects(:cancel).with(id: subscription.processor_id, effective_from: "immediately")
      .twice.returns(OpenStruct.new(status: "canceled"))

    [{status: "paused", pause_starts_at: 1.day.ago}, {status: "past_due"}].each do |attributes|
      subscription.update!(ends_at: nil, **attributes)
      subscription.customer.owner.cancel_active_pay_subscriptions!
      assert subscription.reload.ended?
    end
  end

  test "deleting a user cancels paused and past due Paddle Classic subscriptions" do
    subscription = pay_subscriptions(:paddle_classic)
    Pay::PaddleClassic::Subscription.any_instance.stubs(:api_record).returns(::Paddle::Classic::User.new(state: "paused"))
    ::Paddle::Classic::UsersResource.any_instance.expects(:cancel).with(subscription_id: subscription.processor_id).times(4)

    # Syncs and webhooks can leave a past ends_at on subscriptions that are still running
    ["paused", "past_due"].product([nil, 1.day.ago]).each do |status, ends_at|
      subscription.update!(status: status, ends_at: ends_at)
      subscription.customer.owner.cancel_active_pay_subscriptions!
      assert_equal "canceled", subscription.reload.status
    end
  end

  test "deleting a user skips Paddle subscriptions that are already canceled" do
    pay_subscriptions(:paddle_billing).update!(status: "canceled", ends_at: 1.day.ago)
    pay_subscriptions(:paddle_classic).update!(status: "canceled", ends_at: 1.day.ago)
    ::Paddle::Subscription.expects(:cancel).never
    ::Paddle::Classic::UsersResource.any_instance.expects(:cancel).never

    pay_subscriptions(:paddle_billing).customer.owner.destroy!
    pay_subscriptions(:paddle_classic).customer.owner.destroy!
  end

  test "deleting a user still skips inactive subscriptions on other processors" do
    subscription = pay_subscriptions(:fake)
    subscription.update!(status: "past_due")

    users(:fake).destroy!

    assert_equal "past_due", subscription.reload.status
  end

  test "deleting a user skips historical past due subscriptions when Stripe is disabled" do
    Pay::Stripe.stubs(:enabled?).returns(false)
    pay_subscriptions(:stripe).update!(status: "past_due")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).never

    users(:stripe).destroy!
  end

  test "a cancellation error from another processor does not prevent Stripe cancellation" do
    user = users(:lemon_squeezy)
    customer = user.add_payment_processor(:stripe, processor_id: "cus_other")
    subscription = create_stripe_subscription(customer: customer, processor_id: "sub_due", status: "past_due")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).once.returns(stripe_event("subscription.deleted").data.object)

    assert_raises(Pay::NotSupportedError) { user.destroy! }
    assert subscription.reload.ended?
  end

  test "deleting a user retries only the failed Stripe cancellation" do
    first = pay_subscriptions(:stripe)
    second = create_stripe_subscription(processor_id: "sub_other")
    first.update!(status: "past_due", stripe_account: "acct_123")
    canceled = stripe_event("subscription.deleted").data.object
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(first.processor_id, anything, {stripe_account: "acct_123"})
      .twice.raises(::Stripe::APIConnectionError.new("Timeout")).then.returns(canceled)
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(second.processor_id, anything, {}).once.returns(canceled)

    assert_enqueued_jobs 1 do
      users(:stripe).destroy!
    end
    assert second.reload.ended?
    assert first.reload.past_due?

    perform_enqueued_jobs
    assert first.reload.ended?
  end

  test "a cancellation retry skips a subscription already canceled by a webhook" do
    subscription = pay_subscriptions(:stripe)
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).once.raises(::Stripe::APIConnectionError.new("Timeout"))

    assert_enqueued_jobs 1 do
      users(:stripe).destroy!
    end
    subscription.update!(status: "canceled", ends_at: Time.current)
    perform_enqueued_jobs
  end

  test "a cancellation retry reconciles a Stripe cancellation when its webhook never arrived" do
    subscription = pay_subscriptions(:stripe)
    subscription.update!(status: "past_due", stripe_account: "acct_123")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).twice
      .raises(::Stripe::InvalidRequestError.new("No such subscription", "id", code: "resource_missing"))
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).with(subscription.processor_id, anything, {stripe_account: "acct_123"})
      .returns(fake_stripe_subscription(id: subscription.processor_id, status: "canceled", ended_at: 1.minute.ago.to_i))

    users(:stripe).destroy!
    perform_enqueued_jobs

    assert subscription.reload.ended?
    assert_no_enqueued_jobs
  end

  test "a failed cancellation job retries when Stripe still reports an active subscription" do
    subscription = pay_subscriptions(:stripe)
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).times(3)
      .raises(::Stripe::APIConnectionError.new("Timeout"))
      .then.raises(::Stripe::InvalidRequestError.new("No such subscription", "id", code: "resource_missing"))
      .then.returns(stripe_event("subscription.deleted").data.object)
    ::Stripe::SubscriptionService.any_instance.expects(:retrieve).returns(fake_stripe_subscription(id: subscription.processor_id))

    users(:stripe).destroy!
    perform_enqueued_jobs
    assert_enqueued_jobs 1, only: Pay::Stripe::CancelSubscriptionJob
    perform_enqueued_jobs

    assert subscription.reload.ended?
  end

  test "a cancellation retry leaves a transferred customer alone" do
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).once.raises(::Stripe::APIConnectionError.new("Timeout"))

    users(:stripe).destroy!
    pay_customers(:stripe).update!(owner: users(:none))
    perform_enqueued_jobs

    assert pay_subscriptions(:stripe).reload.active?
  end

  test "an unavailable queue surfaces the Stripe error after the remaining cancellations" do
    subscription = pay_subscriptions(:stripe)
    other = create_stripe_subscription(processor_id: "sub_other")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(subscription.processor_id, anything, {})
      .raises(::Stripe::APIConnectionError.new("Timeout"))
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(other.processor_id, anything, {})
      .returns(stripe_event("subscription.deleted").data.object)
    ActiveJob::QueueAdapters::TestAdapter.any_instance.expects(:enqueue).raises(ActiveJob::EnqueueError.new("Unavailable"))

    assert_raises(Pay::Stripe::Error) { users(:stripe).destroy! }
    assert other.reload.ended?
  end

  test "an inline adapter that cannot schedule retries still allows the next cancellation" do
    Pay::Stripe::CancelSubscriptionJob.stubs(:queue_adapter).returns(ActiveJob::QueueAdapters::InlineAdapter.new)
    subscription = pay_subscriptions(:stripe)
    other = create_stripe_subscription(processor_id: "sub_other")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(subscription.processor_id, anything, {})
      .twice.raises(::Stripe::APIConnectionError.new("Timeout"))
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).with(other.processor_id, anything, {})
      .returns(stripe_event("subscription.deleted").data.object)

    assert_raises(NotImplementedError) { users(:stripe).destroy! }
    assert other.reload.ended?
  end

  test "rolling back owner deletion leaves Stripe billing alone" do
    pay_subscriptions(:stripe).update!(status: "past_due")
    ::Stripe::SubscriptionService.any_instance.expects(:cancel).never

    assert_no_enqueued_jobs do
      User.transaction(requires_new: true) do
        users(:stripe).destroy!
        raise ActiveRecord::Rollback
      end
    end
  end

  test "set merchant processor" do
    account = accounts(:one)
    refute account.merchant_processor

    assert_difference "Pay::Merchant.count" do
      account.set_merchant_processor :stripe
    end

    assert account.merchant_processor
  end

  test "set merchant processor requires allow_fake for the fake processor" do
    account = accounts(:one)
    assert_raises(Pay::Error) { account.set_merchant_processor("FakeProcessor") }
    assert_equal Pay::FakeProcessor::Merchant, account.set_merchant_processor(:fake_processor, allow_fake: true).class
    assert_equal "fake_processor", account.merchant_processor.processor
  end

  test "default_payment_processor option" do
    original_value = User.pay_default_payment_processor
    User.pay_default_payment_processor = :fake_processor
    payment_processor = users(:none).payment_processor
    assert payment_processor
    assert_equal "fake_processor", payment_processor.processor
  ensure
    User.pay_default_payment_processor = original_value
  end

  test "add payment processor without making it default" do
    user = users(:stripe)
    assert_equal "stripe", user.payment_processor.processor

    result = user.add_payment_processor :fake_processor, allow_fake: true
    assert_not_equal "stripe", result.processor
    assert_equal "stripe", user.payment_processor.processor
  end
end
