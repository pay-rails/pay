require "test_helper"

class Pay::PaddleBilling::SubscriptionTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:paddle_billing)
  end

  test "sync_from_transaction is deprecated in favor of Pay::PaddleBilling.sync_transaction" do
    Pay::PaddleBilling.expects(:sync_transaction).with("txn_1").returns(:synced)

    assert_deprecated(/Pay::PaddleBilling.sync_transaction/, Pay.deprecator) do
      assert_equal :synced, Pay::PaddleBilling::Subscription.sync_from_transaction("txn_1")
    end
  end

  test "paddle billing processor subscription" do
    assert_equal @pay_customer.subscription.api_record.class, ::Paddle::Subscription
    assert_equal "active", @pay_customer.subscription.status
  end

  test "paddle billing can swap plans" do
    subscription = @pay_customer.subscription
    subscription.swap("pri_01hdhgfz095acjty3988zjyz03")
    assert_equal "pri_01hdhgfz095acjty3988zjyz03", subscription.api_record.items.first.price.id
    assert_equal "active", @pay_customer.subscription.status
  end

  test "paddle billing change_quantity keeps add-ons" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1], ["pri_addon", 2])
    expects_items_update([{price_id: "pri_seat", quantity: 5}, {price_id: "pri_addon", quantity: 2}])

    pay_subscription.change_quantity(5)

    assert_equal 5, pay_subscription.reload.quantity
    assert_equal "pri_seat", pay_subscription.processor_plan
  end

  test "paddle billing swap keeps add-ons" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5], ["pri_addon", 2])
    expects_items_update([{price_id: "pri_new", quantity: 5}, {price_id: "pri_addon", quantity: 2}])

    pay_subscription.swap("pri_new")

    assert_equal "pri_new", pay_subscription.reload.processor_plan
    assert_equal 5, pay_subscription.quantity
  end

  test "paddle billing change_quantity and swap send only the plan when there are no add-ons" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1])

    expects_items_update([{price_id: "pri_seat", quantity: 5}], proration_billing_mode: "do_not_bill")
    pay_subscription.change_quantity(5, proration_billing_mode: "do_not_bill")

    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5])
    expects_items_update([{price_id: "pri_new", quantity: 5}])
    pay_subscription.swap("pri_new")
  end

  test "paddle billing change_quantity and swap find the plan when an add-on is listed first" do
    pay_subscription = paddle_billing_subscription_with(["pri_addon", 2], ["pri_seat", 1], plan: "pri_seat")

    expects_items_update([{price_id: "pri_addon", quantity: 2}, {price_id: "pri_seat", quantity: 5}])
    pay_subscription.change_quantity(5)

    pay_subscription = paddle_billing_subscription_with(["pri_addon", 2], ["pri_seat", 5], plan: "pri_seat")
    expects_items_update([{price_id: "pri_addon", quantity: 2}, {price_id: "pri_new", quantity: 5}])
    pay_subscription.swap("pri_new")
  end

  test "paddle billing change_quantity doesn't send one-time items" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1], ["pri_setup", 1, false], ["pri_addon", 2])
    expects_items_update([{price_id: "pri_seat", quantity: 5}, {price_id: "pri_addon", quantity: 2}])

    pay_subscription.change_quantity(5)
  end

  test "paddle billing change_quantity reads the items from Paddle instead of the cached api_record" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1])
    pay_subscription.api_record
    ::Paddle::Subscription.stubs(:retrieve).with(id: pay_subscription.processor_id).returns(paddle_billing_items(["pri_seat", 1], ["pri_addon", 2]))
    updated = paddle_billing_items(["pri_seat", 5], ["pri_addon", 2])
    expects_items_update([{price_id: "pri_seat", quantity: 5}, {price_id: "pri_addon", quantity: 2}]).returns(updated)

    pay_subscription.change_quantity(5)

    assert_same updated, pay_subscription.api_record
  end

  test "paddle billing swap to an add-on's price replaces the add-on" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5], ["pri_addon", 2], ["pri_other", 1])
    expects_items_update([{price_id: "pri_addon", quantity: 5}, {price_id: "pri_other", quantity: 1}])

    pay_subscription.swap("pri_addon")

    assert_equal 5, pay_subscription.reload.quantity
  end

  test "paddle billing swap sends the items it is given" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5], ["pri_addon", 2])
    ::Paddle::Subscription.expects(:retrieve).never
    expects_items_update([{price_id: "pri_yearly", quantity: 3}])

    pay_subscription.swap("pri_yearly", items: [{price_id: "pri_yearly", quantity: 3}])

    assert_equal "pri_yearly", pay_subscription.reload.processor_plan
    assert_equal 3, pay_subscription.quantity
  end

  test "paddle billing change_quantity and swap use the only item when the stored plan is out of date" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1], plan: "pri_old")
    expects_items_update([{price_id: "pri_seat", quantity: 5}])
    pay_subscription.change_quantity(5)
    assert_equal ["pri_seat", 5], pay_subscription.reload.values_at(:processor_plan, :quantity)

    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5], plan: "pri_old")
    expects_items_update([{price_id: "pri_new", quantity: 5}])
    pay_subscription.swap("pri_new")
  end

  test "paddle billing swap keeps Paddle's quantity when the stored one is out of date" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 10], ["pri_addon", 2])
    pay_subscription.update!(quantity: 5)
    expects_items_update([{price_id: "pri_new", quantity: 10}, {price_id: "pri_addon", quantity: 2}])

    pay_subscription.swap("pri_new")

    assert_equal 10, pay_subscription.reload.quantity
  end

  test "paddle billing swap accepts items with string keys" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5])
    expects_items_update([{price_id: "pri_yearly", quantity: 3}])

    pay_subscription.swap("pri_yearly", items: [{"price_id" => "pri_yearly", "quantity" => 3}])

    assert_equal ["pri_yearly", 3], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing swap raises when the given items don't include the plan" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5])
    ::Paddle::Subscription.expects(:update).never

    assert_raises(ArgumentError) { pay_subscription.swap("pri_yearly", items: [{price_id: "pri_other", quantity: 3}]) }
    assert_equal "pri_seat", pay_subscription.reload.processor_plan
  end

  test "paddle billing change_quantity and swap raise when the plan isn't one of several items" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1], ["pri_addon", 2], plan: "pri_old")
    ::Paddle::Subscription.expects(:update).never

    assert_match "pri_old", assert_raises(Pay::PaddleBilling::Error) { pay_subscription.change_quantity(5) }.message
    assert_match "pri_old", assert_raises(Pay::PaddleBilling::Error) { pay_subscription.swap("pri_new") }.message
    assert_equal ["pri_old", 1], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing change_quantity and swap change nothing when the items can't be read" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    ::Paddle::Subscription.expects(:retrieve).twice.raises(::Paddle::Errors::TooManyRequestsError.new({"error" => {"code" => "too_many_requests"}}, 429))
    ::Paddle::Subscription.expects(:update).never

    assert_raises(Pay::PaddleBilling::Error) { pay_subscription.change_quantity(5) }
    assert_raises(Pay::PaddleBilling::Error) { pay_subscription.swap("pri_new") }
    assert_equal ["pri_01hdksn8x95etgcxt1q80f8h1n", 1], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing swap keeps the plan's quantity when its webhook is processed first" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 5], ["pri_addon", 2])
    # The new plan's item was created last, so Paddle may list it after the add-on
    swapped = paddle_billing_items(["pri_addon", 2], ["pri_new", 5])
    ::Paddle::Subscription.expects(:update).with do |params|
      Pay::PaddleBilling::Subscription.sync(swapped.id, object: swapped)
      params[:items] == [{price_id: "pri_new", quantity: 5}, {price_id: "pri_addon", quantity: 2}]
    end

    pay_subscription.swap("pri_new")

    assert_equal ["pri_new", 5], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync follows the current plan when an add-on is listed first" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1], ["pri_addon", 2])
    object = paddle_billing_items(["pri_addon", 2], ["pri_seat", 5])

    Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert_equal ["pri_seat", 5], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync uses the first item when the current plan is gone" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1], ["pri_addon", 2])
    object = paddle_billing_items(["pri_new", 3], ["pri_addon", 2])
    ::Paddle::Subscription.stubs(:retrieve).with(id: object.id).returns(object)

    Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert_equal ["pri_new", 3], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync creates the subscription with the plan when a marked add-on is listed first" do
    pay_subscriptions(:paddle_billing).delete
    object = paddle_billing_items(["pri_addon", 2, true, {"pay_addon" => true}], ["pri_seat", 5])

    pay_subscription = Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert_equal ["pri_seat", 5], pay_subscription.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync corrects a stored plan that is a marked add-on" do
    addon = ["pri_addon", 2, true, {"pay_addon" => "true"}]
    pay_subscription = paddle_billing_subscription_with(addon, ["pri_new", 5])
    late = paddle_billing_items(addon, ["pri_old", 3])

    Pay::PaddleBilling::Subscription.sync(late.id, object: late)

    assert_equal ["pri_new", 5], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync uses the first item when every item is a marked add-on" do
    pay_subscriptions(:paddle_billing).delete
    object = paddle_billing_items(["pri_addon", 2, true, {"pay_addon" => true}])

    assert_equal "pri_addon", Pay::PaddleBilling::Subscription.sync(object.id, object: object).processor_plan
  end

  test "paddle billing change_quantity changes the plan when the stored plan is a marked add-on" do
    pay_subscription = paddle_billing_subscription_with(["pri_addon", 2, true, {"pay_addon" => true}], ["pri_seat", 1])
    expects_items_update([{price_id: "pri_addon", quantity: 2}, {price_id: "pri_seat", quantity: 5}])

    pay_subscription.change_quantity(5)

    assert_equal ["pri_seat", 5], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync reads the current items when a late webhook doesn't include the plan" do
    pay_subscription = paddle_billing_subscription_with(["pri_addon", 2], ["pri_new", 5], plan: "pri_new")
    late = paddle_billing_items(["pri_addon", 2], ["pri_seat", 5])

    Pay::PaddleBilling::Subscription.sync(late.id, object: late)

    assert_equal ["pri_new", 5], pay_subscription.reload.values_at(:processor_plan, :quantity)
  end

  test "paddle billing sync of a canceled subscription removes the customer's payment methods" do
    @pay_customer.payment_methods.create!(processor_id: "pm_paddle", payment_method_type: "card")
    object = paddle_billing_subscription_event("status" => "canceled", "paused_at" => 1.day.ago.iso8601)

    subscription = Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert_equal "canceled", subscription.status
    refute subscription.paused?
    assert_empty @pay_customer.payment_methods.reload
  end

  test "paddle billing sync retries with a fresh read after a stale lookup" do
    object = paddle_billing_subscription_event
    existing = @pay_customer.subscriptions.create!(processor_id: object.id, name: "default", processor_plan: "default", status: "active")
    Pay::PaddleBilling::Subscription.stubs(:find_by).returns(nil).then.returns(existing)
    ::Paddle::Subscription.expects(:retrieve).with(id: object.id).twice.returns(object)
    Pay::PaddleBilling::Subscription.stubs(:sleep)

    assert_equal existing, Pay::PaddleBilling::Subscription.sync(object.id)
  end

  test "paddle billing pause keeps the subscription active until the pause starts" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pause_starts_at = 10.days.from_now.change(usec: 0)
    ::Paddle::Subscription.expects(:pause).with(id: pay_subscription.processor_id).returns(
      ::Paddle::Subscription.new(status: "active", paused_at: nil, scheduled_change: {action: "pause", effective_at: pause_starts_at.iso8601, resume_at: nil})
    )

    pay_subscription.pause

    assert_equal "active", pay_subscription.status
    assert_equal pause_starts_at, pay_subscription.pause_starts_at
    assert pay_subscription.paused?
    assert pay_subscription.on_grace_period?
    assert pay_subscription.active?
    assert pay_subscription.resumable?
    assert_includes Pay::Subscription.active, pay_subscription

    # Without a webhook, the pause still takes effect when the period ends
    travel_to 11.days.from_now do
      assert pay_subscription.paused?
      refute pay_subscription.on_grace_period?
      refute pay_subscription.active?
      assert pay_subscription.resumable?
      assert_includes Pay::Subscription.paused, pay_subscription
      refute_includes Pay::Subscription.active, pay_subscription
    end
  end

  test "paddle billing sync of a scheduled pause matches pausing locally" do
    pause_starts_at = 10.days.from_now.change(usec: 0)
    object = paddle_billing_subscription_event("scheduled_change" => {"action" => "pause", "effective_at" => pause_starts_at.iso8601, "resume_at" => nil})

    pay_subscription = Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert_equal "active", pay_subscription.status
    assert_equal pause_starts_at, pay_subscription.pause_starts_at
    assert pay_subscription.paused?
    assert pay_subscription.on_grace_period?
    assert pay_subscription.active?
    assert pay_subscription.resumable?
  end

  test "paddle billing sync of a paused subscription is paused and not active" do
    object = paddle_billing_subscription_event("status" => "paused", "paused_at" => 1.day.ago.iso8601)

    pay_subscription = Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert pay_subscription.paused?
    refute pay_subscription.on_grace_period?
    refute pay_subscription.active?
    assert pay_subscription.resumable?
  end

  test "paddle billing sync clears pause_resumes_at once the subscription is active again" do
    resumes_at = 10.days.from_now.change(usec: 0)
    paused = paddle_billing_subscription_event("status" => "paused", "paused_at" => 1.day.ago.iso8601, "scheduled_change" => {"action" => "resume", "effective_at" => resumes_at.iso8601, "resume_at" => nil})
    pay_subscription = Pay::PaddleBilling::Subscription.sync(paused.id, object: paused)
    assert_equal resumes_at, pay_subscription.pause_resumes_at

    active = paddle_billing_subscription_event("status" => "active", "paused_at" => nil, "scheduled_change" => nil)
    pay_subscription = Pay::PaddleBilling::Subscription.sync(active.id, object: active)

    assert_nil pay_subscription.pause_resumes_at
  end

  test "paddle billing sync clears pause_resumes_at when a scheduled resume is removed" do
    paused = paddle_billing_subscription_event("status" => "paused", "paused_at" => 1.day.ago.iso8601, "scheduled_change" => {"action" => "resume", "effective_at" => 10.days.from_now.iso8601, "resume_at" => nil})
    assert Pay::PaddleBilling::Subscription.sync(paused.id, object: paused).pause_resumes_at?

    paused = paddle_billing_subscription_event("status" => "paused", "paused_at" => 1.day.ago.iso8601, "scheduled_change" => nil)
    pay_subscription = Pay::PaddleBilling::Subscription.sync(paused.id, object: paused)

    assert pay_subscription.paused?
    assert_nil pay_subscription.pause_resumes_at
  end

  test "paddle billing sync of a scheduled pause stores when it resumes" do
    pause_starts_at = 10.days.from_now.change(usec: 0)
    resumes_at = 40.days.from_now.change(usec: 0)
    object = paddle_billing_subscription_event("scheduled_change" => {"action" => "pause", "effective_at" => pause_starts_at.iso8601, "resume_at" => resumes_at.iso8601})

    pay_subscription = Pay::PaddleBilling::Subscription.sync(object.id, object: object)

    assert_equal pause_starts_at, pay_subscription.pause_starts_at
    assert_equal resumes_at, pay_subscription.pause_resumes_at
  end

  test "paddle billing cancel with a scheduled pause clears pause_resumes_at" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(pause_starts_at: 10.days.from_now, pause_resumes_at: 40.days.from_now)
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).returns(::Paddle::Subscription.new(status: "active"))
    ::Paddle::Subscription.expects(:cancel).returns(
      ::Paddle::Subscription.new(status: "active", scheduled_change: {action: "cancel", effective_at: 10.days.from_now.iso8601})
    )

    pay_subscription.cancel

    assert_nil pay_subscription.pause_resumes_at
  end

  test "paddle billing resume clears pause_resumes_at" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "paused", pause_starts_at: 1.day.ago, pause_resumes_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:resume).with(id: pay_subscription.processor_id, effective_from: "immediately")

    pay_subscription.resume

    assert_nil pay_subscription.pause_resumes_at
  end

  test "paddle billing resume before the pause starts removes the scheduled pause" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(pause_starts_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).returns(::Paddle::Subscription.new(status: "active"))
    ::Paddle::Subscription.expects(:resume).never

    pay_subscription.resume

    assert_equal "active", pay_subscription.status
    assert_nil pay_subscription.pause_starts_at
    refute pay_subscription.paused?
    assert pay_subscription.active?
  end

  test "paddle billing resume during the grace period removes the scheduled cancellation" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(ends_at: 10.days.from_now)
    assert pay_subscription.resumable?
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).returns(::Paddle::Subscription.new(status: "active"))
    ::Paddle::Subscription.expects(:resume).never

    pay_subscription.resume

    refute pay_subscription.reload.canceled?
    assert_equal "active", pay_subscription.status
    travel_to(11.days.from_now) { assert pay_subscription.active? }
  end

  test "paddle billing resume of a scheduled cancellation or pause keeps the status" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    ::Paddle::Subscription.expects(:resume).never

    [["trialing", :ends_at], ["trialing", :pause_starts_at], ["past_due", :ends_at]].each do |status, scheduled|
      pay_subscription.update!(:status => status, scheduled => 10.days.from_now)
      ::Paddle::Subscription.stubs(:update).returns(::Paddle::Subscription.new(status: status))

      assert_equal true, pay_subscription.resume

      assert_equal status, pay_subscription.reload.status
      assert_nil pay_subscription.public_send(scheduled)
    end
  end

  # Pay 12.1 and older stored a scheduled pause as already paused
  test "paddle billing resume of a scheduled pause stored as paused only removes the scheduled pause" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "paused", pause_starts_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).returns(::Paddle::Subscription.new(status: "active"))
    ::Paddle::Subscription.expects(:resume).never

    pay_subscription.resume

    assert_equal "active", pay_subscription.reload.status
    refute pay_subscription.paused?
  end

  test "paddle billing resume raises once the subscription has ended" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "canceled", ends_at: 1.second.ago)
    ::Paddle::Subscription.expects(:update).never
    ::Paddle::Subscription.expects(:resume).never

    refute pay_subscription.resumable?
    assert_raises(Pay::Error) { pay_subscription.resume }
  end

  test "paddle billing resume keeps the scheduled cancellation if Paddle rejects the change" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(ends_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:update).raises(::Paddle::Errors::BadRequestError.new({"error" => {"code" => "subscription_locked", "detail" => "Subscription is locked"}}, 400))

    assert_raises(Pay::PaddleBilling::Error) { pay_subscription.resume }

    assert pay_subscription.reload.on_grace_period?
  end

  test "paddle billing resume of a paused subscription with a scheduled cancellation removes it and resumes" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "paused", pause_starts_at: 1.day.ago, ends_at: 10.days.from_now)
    calls = sequence("calls")
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).in_sequence(calls).returns(::Paddle::Subscription.new(status: "paused"))
    ::Paddle::Subscription.expects(:resume).with(id: pay_subscription.processor_id, effective_from: "immediately").in_sequence(calls)

    pay_subscription.resume

    refute pay_subscription.canceled?
    refute pay_subscription.paused?
    assert pay_subscription.active?
  end

  test "paddle billing resume after the pause starts resumes immediately" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "paused", pause_starts_at: 1.day.ago)
    ::Paddle::Subscription.expects(:resume).with(id: pay_subscription.processor_id, effective_from: "immediately")

    pay_subscription.resume

    assert_equal "active", pay_subscription.status
    refute pay_subscription.paused?
    assert pay_subscription.active?
  end

  test "paddle billing wraps Paddle API errors in Pay::PaddleBilling::Error" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    ::Paddle::Subscription.expects(:pause).raises(::Paddle::Errors::BadRequestError.new({"error" => {"code" => "subscription_locked", "detail" => "Subscription is locked"}}, 400))
    error = assert_raises(Pay::PaddleBilling::Error) { pay_subscription.pause }
    assert_equal "Error 400: Subscription is locked 'subscription_locked'", error.message
  end

  test "paddle billing swap wraps Paddle API errors in Pay::PaddleBilling::Error" do
    pay_subscription = paddle_billing_subscription_with(["pri_seat", 1])
    ::Paddle::Subscription.expects(:update).raises(::Paddle::Errors::BadRequestError.new({"error" => {"code" => "subscription_locked", "detail" => "Subscription is locked"}}, 400))

    error = assert_raises(Pay::PaddleBilling::Error) { pay_subscription.swap("pri_01hdhgfz095acjty3988zjyz03") }

    assert_equal "Error 400: Subscription is locked 'subscription_locked'", error.message
    assert_not_equal "pri_01hdhgfz095acjty3988zjyz03", pay_subscription.reload.processor_plan
  end

  test "paddle billing cancel with a scheduled pause removes the pause and cancels at the end of the period" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(pause_starts_at: 10.days.from_now)
    ends_at = 10.days.from_now.change(usec: 0)
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).returns(::Paddle::Subscription.new(status: "active"))
    ::Paddle::Subscription.expects(:cancel).with(id: pay_subscription.processor_id, effective_from: "next_billing_period").returns(
      ::Paddle::Subscription.new(status: "active", scheduled_change: {action: "cancel", effective_at: ends_at.iso8601})
    )

    pay_subscription.cancel

    assert_equal ends_at, pay_subscription.ends_at
    assert_nil pay_subscription.pause_starts_at
    refute pay_subscription.paused?
    assert pay_subscription.on_grace_period?
    assert pay_subscription.active?
  end

  test "paddle billing cancel_now! with a scheduled pause removes the pause and cancels immediately" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(pause_starts_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:update).with(id: pay_subscription.processor_id, scheduled_change: nil).returns(::Paddle::Subscription.new(status: "active"))
    ::Paddle::Subscription.expects(:cancel).with(id: pay_subscription.processor_id, effective_from: "immediately").returns(
      ::Paddle::Subscription.new(status: "canceled", scheduled_change: nil)
    )

    pay_subscription.cancel_now!

    assert_equal "canceled", pay_subscription.status
    assert_nil pay_subscription.pause_starts_at
    refute pay_subscription.active?
  end

  test "paddle billing cancel_now! with a scheduled cancellation cancels immediately" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(ends_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:update).never
    ::Paddle::Subscription.expects(:cancel).with(id: pay_subscription.processor_id, effective_from: "immediately").returns(
      ::Paddle::Subscription.new(status: "canceled", scheduled_change: nil)
    )

    pay_subscription.cancel_now!

    assert_equal "canceled", pay_subscription.status
    assert pay_subscription.ended?
    refute pay_subscription.on_grace_period?
    refute pay_subscription.active?
  end

  test "paddle billing cancel with a scheduled cancellation does nothing" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(ends_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:cancel).never

    pay_subscription.cancel

    assert pay_subscription.on_grace_period?
  end

  test "paddle billing cancel_now! does nothing once the subscription has ended" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "canceled", ends_at: 1.day.ago)
    ::Paddle::Subscription.expects(:cancel).never

    pay_subscription.cancel_now!

    assert pay_subscription.ended?
  end

  test "paddle billing cancel of a paused subscription cancels immediately" do
    pay_subscription = pay_subscriptions(:paddle_billing)
    pay_subscription.update!(status: "paused", pause_starts_at: 1.day.ago, pause_resumes_at: 10.days.from_now)
    ::Paddle::Subscription.expects(:update).never
    ::Paddle::Subscription.expects(:cancel).with(id: pay_subscription.processor_id, effective_from: "immediately").returns(
      ::Paddle::Subscription.new(status: "canceled", scheduled_change: nil)
    )

    pay_subscription.cancel

    assert_equal "canceled", pay_subscription.status
    assert_nil pay_subscription.pause_resumes_at
    refute pay_subscription.paused?
    refute pay_subscription.resumable?
  end

  test "pay_processor is derived from the class namespace" do
    assert_equal "paddle_billing", Pay::PaddleBilling::Subscription.pay_processor
    assert_equal "lemon_squeezy", Pay::LemonSqueezy::Charge.pay_processor
    assert_equal "stripe", Pay::Stripe::PaymentMethod.pay_processor
  end

  private

  # Items are [price, quantity], optionally followed by recurring and the price's custom data
  def paddle_billing_items(*items)
    paddle_billing_subscription_event(**paddle_billing_items_data(*items))
  end

  def paddle_billing_items_data(*items)
    items = items.map { |price, quantity, recurring = true, custom_data = nil| {"price" => {"id" => price, "custom_data" => custom_data}, "quantity" => quantity, "recurring" => recurring, "status" => "active"} }
    {"id" => pay_subscriptions(:paddle_billing).processor_id, "customer_id" => @pay_customer.processor_id, "status" => "active", "items" => items}
  end

  # The subscription as Pay stores it, with Paddle returning the given items
  def paddle_billing_subscription_with(*items, plan: items.first.first)
    quantity = items.find { |price, _| price == plan }&.second || 1
    pay_subscriptions(:paddle_billing).tap do |pay_subscription|
      pay_subscription.update!(processor_plan: plan, quantity: quantity)
      ::Paddle::Subscription.stubs(:retrieve).with(id: pay_subscription.processor_id).returns(::Paddle::Subscription.new(paddle_billing_items_data(*items)))
    end
  end

  def expects_items_update(items, proration_billing_mode: "prorated_immediately")
    ::Paddle::Subscription.expects(:update).with(id: pay_subscriptions(:paddle_billing).processor_id, items: items, proration_billing_mode: proration_billing_mode)
  end

  def paddle_billing_subscription_event(**data)
    paddle_billing_event("subscription.created", overrides: {"data" => data.stringify_keys.merge("customer_id" => @pay_customer.processor_id)})
  end
end
