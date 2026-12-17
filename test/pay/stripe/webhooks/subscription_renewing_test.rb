require "test_helper"

class Pay::Stripe::Webhooks::SubscriptionRenewingTest < ActiveSupport::TestCase
  setup do
    @event = stripe_event("invoice.upcoming")
    @pay_customer = pay_customers(:stripe)
    @pay_customer.update(processor_id: @event.data.object.customer)
  end

  test "yearly subscription should receive renewal email" do
    ::Stripe::PriceService.any_instance.expects(:retrieve).returns(fake_stripe_price(interval: "year"))

    create_stripe_subscription(processor_id: @event.data.object.parent.subscription_details.subscription)
    Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    assert_enqueued_emails 1
  end

  test "monthly subscription should not receive renewal email" do
    ::Stripe::PriceService.any_instance.expects(:retrieve).returns(fake_stripe_price(interval: "month"))

    create_stripe_subscription(processor_id: @event.data.object.parent.subscription_details.subscription)
    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    end
  end

  test "an invoice without a next payment attempt skips the price lookup" do
    create_stripe_subscription(processor_id: @event.data.object.parent.subscription_details.subscription)
    @event.data.object.next_payment_attempt = nil
    ::Stripe::PriceService.any_instance.expects(:retrieve).never

    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    end
  end

  test "a renewal without a priced subscription line skips the email" do
    create_stripe_subscription(processor_id: @event.data.object.parent.subscription_details.subscription)
    @event.data.object.lines.first.pricing = nil
    ::Stripe::PriceService.any_instance.expects(:retrieve).never

    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    end
  end

  test "an empty invoice skips the reminder" do
    create_stripe_subscription(processor_id: @event.data.object.parent.subscription_details.subscription)
    @event.data.object.lines.data.clear
    ::Stripe::PriceService.any_instance.expects(:retrieve).never

    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    end
  end

  test "a renewal uses the subscription price after one-off and unpriced lines" do
    line = json_fixture("stripe/invoice.upcoming").dig("object", "lines", "data", 0)
    one_off = line.merge("parent" => {"type" => "invoice_item_details"}, "pricing" => {"price_details" => {"price" => "price_once"}})
    lines = [one_off, line.merge("pricing" => nil), line]
    event = stripe_event("invoice.upcoming", account: "acct_123", overrides: {"object" => {"lines" => {"data" => lines}}})
    create_stripe_subscription(processor_id: event.data.object.parent.subscription_details.subscription)
    ::Stripe::PriceService.any_instance.expects(:retrieve).with("price_1234", {}, {stripe_account: "acct_123"}).returns(fake_stripe_price(interval: "year"))

    assert_enqueued_emails 1 do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(event)
    end
  end

  test "prorations and lines for other subscriptions are not renewals" do
    line = json_fixture("stripe/invoice.upcoming").dig("object", "lines", "data", 0)
    lines = [
      line.deep_merge("parent" => {"subscription_item_details" => {"subscription" => "sub_other"}}),
      line.deep_merge("parent" => {"subscription_item_details" => {"proration" => true}})
    ]
    event = stripe_event("invoice.upcoming", overrides: {"object" => {"lines" => {"data" => lines}}})
    create_stripe_subscription(processor_id: event.data.object.parent.subscription_details.subscription)
    ::Stripe::PriceService.any_instance.expects(:retrieve).never

    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(event)
    end
  end

  test "a truncated invoice without a renewal line uses the subscription's saved price" do
    invoice = @event.data.object
    invoice.lines.first.parent.subscription_item_details.proration = true
    invoice.lines.has_more = true
    subscription = create_stripe_subscription(processor_id: invoice.parent.subscription_details.subscription)
    ::Stripe::PriceService.any_instance.expects(:retrieve).with(subscription.processor_plan, {}, {}).returns(fake_stripe_price(interval: "year"))

    assert_enqueued_emails 1 do
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    end
  end

  test "missing subscription should not receive renewal email" do
    assert_no_enqueued_emails do
      create_stripe_subscription(processor_id: "does-not-exist")
      Pay::Stripe::Webhooks::SubscriptionRenewing.new.call(@event)
    end
  end
end
