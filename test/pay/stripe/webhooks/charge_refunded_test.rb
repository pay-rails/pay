require "test_helper"

class Pay::Stripe::Webhooks::ChargeRefundedTest < ActiveSupport::TestCase
  setup do
    @event = stripe_event("charge.refunded")
    pay_charges(:stripe).update!(processor_id: @event.data.object.id)
    pay_customers(:stripe).update(processor_id: @event.data.object.customer)
  end

  test "a charge is updated with refunded amount" do
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(@event.data.object)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).returns([])

    assert_enqueued_jobs 1 do
      Pay::Stripe::Webhooks::ChargeRefunded.new.call(@event)
    end

    assert_equal 500, pay_charges(:stripe).reload.amount_refunded
  end

  test "replayed and out-of-order partial refunds each email their own amount once" do
    second = stripe_event("charge.refunded", overrides: {"object" => {"amount_refunded" => 800, "refunds" => nil}})
    latest = @event.data.object
    latest.amount_refunded = 800
    latest.refunds.data.unshift(::Stripe::Refund.construct_from(id: "re_second", object: "refund", amount: 300, status: "succeeded"))
    first = stripe_event("charge.refunded", overrides: {"object" => {"refunds" => nil}})
    ::Stripe::ChargeService.any_instance.stubs(:retrieve).returns(latest)
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])

    assert_enqueued_emails 2 do
      [second, first, second, first].each { |event| Pay::Stripe::Webhooks::ChargeRefunded.new.call(event) }
    end

    assert_equal 800, pay_charges(:stripe).reload.amount_refunded
    perform_enqueued_jobs
    emails = ActionMailer::Base.deliveries.last(2)
    [300, 500].each_with_index do |amount, index|
      expected = Pay::Currency.format(amount, currency: "usd")
      assert_includes emails[index].text_part.decoded, "Amount: #{expected}"
      assert_includes emails[index].html_part.decoded, "Amount: #{expected}"
    end
  end

  test "a rejected refund email enqueue can be retried" do
    ::Stripe::ChargeService.any_instance.stubs(:retrieve).returns(@event.data.object)
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])
    adapter = Pay.mailer.delivery_job.queue_adapter
    adapter.expects(:enqueue).raises(ActiveJob::EnqueueError.new("Unavailable"))
    handler = Pay::Stripe::Webhooks::ChargeRefunded.new

    assert_raises(ActiveJob::EnqueueError) { handler.call(@event) }
    adapter.unstub(:enqueue)
    assert_enqueued_emails 1 do
      2.times { handler.call(@event) }
    end
  end

  test "a delayed event uses the refund from its snapshot after a different refund fails" do
    @event.data.object.amount_refunded = 800
    latest = stripe_event("charge.refunded").data.object
    latest.refunds.data << ::Stripe::Refund.construct_from(id: "re_failed", object: "refund", amount: 300, status: "failed")
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(latest)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).returns([])

    assert_enqueued_emails 1 do
      Pay::Stripe::Webhooks::ChargeRefunded.new.call(@event)
    end
  end

  test "an older refund outside the first page is found on the connected account" do
    event = stripe_event("charge.refunded", account: "acct_123", overrides: {"object" => {"refunds" => nil}})
    latest = @event.data.object
    latest.amount_refunded = 800
    latest.refunds.data = [::Stripe::Refund.construct_from(id: "re_new", object: "refund", amount: 300, status: "succeeded")]
    latest.refunds.has_more = true
    latest.refunds.url = "/v1/charges/ch_chargeid/refunds"
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(latest)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).returns([])
    page = stub_request(:get, "https://api.stripe.com/v1/charges/ch_chargeid/refunds?starting_after=re_new")
      .with(headers: {"Stripe-Account" => "acct_123"})
      .to_return(body: {object: "list", has_more: false, data: [{id: "re_old", object: "refund", amount: 500, status: "succeeded"}]}.to_json)

    assert_enqueued_emails 1 do
      Pay::Stripe::Webhooks::ChargeRefunded.new.call(event)
    end
    assert_requested page
  end

  test "a failed refund does not trigger an email" do
    @event.data.object.refunds.first.status = "failed"
    ::Stripe::ChargeService.any_instance.expects(:retrieve).returns(@event.data.object)
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).returns([])

    assert_no_enqueued_emails do
      Pay::Stripe::Webhooks::ChargeRefunded.new.call(@event)
    end
  end
end
