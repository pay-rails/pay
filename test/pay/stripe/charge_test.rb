require "test_helper"

class Pay::Stripe::ChargeTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:stripe)
  end

  test "sync stores charge metadata" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge)
    assert_equal({"license_id" => 1}, pay_charge.metadata)
  end

  test "sync stripe charge by ID" do
    assert_difference "Pay::Charge.count" do
      ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])
      ::Stripe::ChargeService.any_instance.stubs(:retrieve).returns(fake_stripe_charge)
      Pay::Stripe::Charge.sync("123")
    end
  end

  test "sync uses the customer it's given instead of looking it up again" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])
    Pay::Customer.expects(:find_by).never
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge, customer: @pay_customer)
    assert_equal @pay_customer, pay_charge.customer
  end

  test "sync looks up the charge's customer when it's given a different one" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns([])
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge, customer: pay_customers(:fake))
    assert_equal @pay_customer, pay_charge.customer
  end

  test "sync stripe charge ignores when customer is missing" do
    assert_no_difference "Pay::Charge.count" do
      Pay::Stripe::Charge.sync("123", object: fake_stripe_charge(customer: "missing"))
    end
  end

  test "stripe sync skips charge without customer" do
    @pay_customer.update!(processor_id: nil)
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge(customer: nil))
    assert_nil pay_charge
  end

  test "sync associates charge with stripe subscription" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns(::Stripe::ListObject.construct_from(object: :list, data: [fake_stripe_invoice_payment]))
    ::Stripe::InvoiceService.any_instance.stubs(:retrieve).returns(fake_stripe_invoice_payment.invoice)
    pay_subscription = @pay_customer.subscriptions.create!(processor_id: "sub_1234", name: "default", processor_plan: "some-plan", status: "active")
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge(invoice: fake_stripe_invoice))
    assert_equal pay_subscription, pay_charge.subscription
  end

  test "sync records stripe invoice" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns(::Stripe::ListObject.construct_from(object: :list, data: [fake_stripe_invoice_payment]))
    ::Stripe::InvoiceService.any_instance.stubs(:retrieve).returns(fake_stripe_invoice_payment.invoice)
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge(invoice: fake_stripe_invoice))
    assert_instance_of ::Stripe::Invoice, pay_charge.stripe_invoice
    assert_equal "in_1234", pay_charge.stripe_invoice.id
  end

  test "sync records stripe receipt_url" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns(::Stripe::ListObject.construct_from(object: :list, data: [fake_stripe_invoice_payment]))
    ::Stripe::InvoiceService.any_instance.stubs(:retrieve).returns(fake_stripe_invoice_payment.invoice)
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge)
    assert_equal "https://pay.stripe.com/receipts/test_receipt", pay_charge.stripe_receipt_url
  end

  test "stripe performing multiple refunds increments total refund amount" do
    @pay_customer.update(processor_id: nil)
    @pay_customer.update_payment_method "pm_card_visa"
    charge = @pay_customer.charge(30_00)
    charge.refund!(10_00)
    charge.refund!(5_00)
    assert_equal 15_00, charge.amount_refunded
  end

  test "sync stripe charge with Link" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns(::Stripe::ListObject.construct_from(object: :list, data: [fake_stripe_invoice_payment]))
    ::Stripe::InvoiceService.any_instance.stubs(:retrieve).returns(fake_stripe_invoice_payment.invoice)
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge(
      payment_method: "pm_0Mt5J5NFr9vQLFLbmIyjBdIM",
      payment_method_details: {
        link: {
          country: "DE"
        },
        type: "link"
      }
    ))

    assert_equal "link", pay_charge.payment_method_type
  end

  test "sync stripe charge balance_transaction" do
    ::Stripe::InvoicePaymentService.any_instance.stubs(:list).returns(::Stripe::ListObject.construct_from(object: :list, data: [fake_stripe_invoice_payment]))
    ::Stripe::InvoiceService.any_instance.stubs(:retrieve).returns(fake_stripe_invoice_payment.invoice)
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge)
    assert_instance_of ::Stripe::BalanceTransaction, pay_charge.stripe_object.balance_transaction
  end

  test "sync stripe invoice discounts and coupons" do
    @pay_customer.update(processor_id: nil)
    @pay_customer.update_payment_method "pm_card_visa"
    invoice = ::Stripe::Invoice.create(customer: @pay_customer.processor_id)
    ::Stripe::InvoiceItem.create(customer: @pay_customer.processor_id, invoice: invoice.id, amount: 1900, discounts: [{coupon: "sirmAxRi"}])
    invoice.pay
    invoice_payments = ::Stripe::InvoicePayment.list(invoice: invoice.id)
    charge = Pay::Stripe::Charge.sync_payment_intent(invoice_payments.first.payment.payment_intent)
    assert_equal "sirmAxRi", charge.stripe_invoice.total_discount_amounts.first.discount.source.coupon.id
    assert_equal 50.0, charge.stripe_invoice.total_discount_amounts.first.discount.source.coupon.percent_off
    # Ensure PDF renders with discounts and labels Total excluding tax separately from Total
    line_items = charge.pdf_line_items
    assert_includes line_items.map { |row| row[2] }, "Total excluding tax"
    assert_includes line_items.map { |row| row[2] }, "Total"
  end

  test "sync uses the customer's stripe_account for invoice lookups when none is given" do
    @pay_customer.update!(stripe_account: "acct_123")
    ::Stripe::InvoicePaymentService.any_instance.expects(:list).with(anything, {stripe_account: "acct_123"}).returns(::Stripe::ListObject.construct_from(object: :list, data: []))
    pay_charge = Pay::Stripe::Charge.sync("123", object: fake_stripe_charge)
    assert_equal "acct_123", pay_charge.stripe_account
  end

  test "sync! defaults to the charge's stripe_account" do
    pay_charge = @pay_customer.charges.create!(processor_id: "ch_123", amount: 19_00, stripe_account: "acct_123")
    Pay::Stripe::Charge.expects(:sync).with("ch_123", stripe_account: "acct_123", customer: @pay_customer)
    pay_charge.sync!
  end

  test "stripe can capture an authorized charge" do
    @pay_customer.update(processor_id: nil)
    @pay_customer.update_payment_method "pm_card_visa"
    charge = @pay_customer.authorize(29_00)
    assert_equal 0, charge.amount_captured

    charge = charge.capture
    assert charge.captured?
    assert_equal 29_00, charge.amount_captured
  end

  test "stripe can issue credit note for a refund for Stripe tax" do
    @pay_customer.update(processor_id: nil)
    @pay_customer.update_payment_method "pm_card_visa"
    pay_subscription = @pay_customer.subscribe(name: "default", plan: "small-monthly")
    # InvoicePayments aren't created immediately, so we must wait until they're available to create a Credit Note
    # Pay::Stripe::Error: (Status 400) (Request req_t6t14FGEokRygN) You can only create a refund if the invoice has a charge associated with it.
    sleep 1 if VCR.current_cassette.recording?
    pay_subscription.charges.last.refund!(5_00)
    pay_subscription.api_record = nil
    invoice = pay_subscription.api_record.latest_invoice
    assert_equal 5_00, invoice.post_payment_credit_notes_amount
    assert_equal 5_00, pay_subscription.charges.last.amount_refunded
  end

  test "pdf_line_items handles nil pricing and unmatched discounts" do
    charge = pay_charges(:stripe)
    charge.update!(
      amount: 10_00,
      currency: "usd",
      data: {
        "stripe_invoice" => {
          "id" => "in_1",
          "object" => "invoice",
          "subtotal" => 10_00,
          "total_excluding_tax" => 10_00,
          "discounts" => ["di_missing"],
          "total_discount_amounts" => [],
          "total_taxes" => [],
          "lines" => {
            "object" => "list",
            "has_more" => false,
            "data" => [
              {
                "id" => "il_1",
                "object" => "line_item",
                "description" => "Custom item",
                "quantity" => 1,
                "amount" => 10_00,
                "currency" => "usd",
                "pricing" => nil,
                "discounts" => ["di_missing"]
              }
            ]
          }
        }
      }
    )

    line_items = charge.pdf_line_items
    assert_equal ["Custom item", 1, nil, "$10.00"], line_items[1]
  end

  test "stripe refund! uses amount_refunded from the expanded charge to avoid double-counting" do
    charge = pay_charges(:stripe)
    charge.update!(amount: 30_00, amount_refunded: 10_00)
    refund = ::Stripe::Refund.construct_from(id: "re_1", object: "refund", amount: 10_00, charge: {id: charge.processor_id, object: "charge", amount_refunded: 10_00})
    ::Stripe::RefundService.any_instance.expects(:create).with({charge: charge.processor_id, amount: 10_00, expand: ["charge"]}, {}).returns(refund)

    charge.refund!(10_00)
    assert_equal 10_00, charge.reload.amount_refunded
  end

  test "stripe refund! preserves caller lines on credit notes" do
    charge = pay_charges(:stripe)
    charge.update!(amount: 30_00, amount_refunded: 0, data: {"stripe_invoice" => {"id" => "in_1234"}})
    custom_lines = [{type: :invoice_line_item, invoice_line_item: "il_1", quantity: 1}]
    credit_note = ::Stripe::CreditNote.construct_from(
      id: "cn_1",
      object: "credit_note",
      refunds: [{refund: {id: "re_1", object: "refund", charge: {id: charge.processor_id, object: "charge", amount_refunded: 5_00}}}]
    )
    ::Stripe::CreditNoteService.any_instance.expects(:create).with(
      {invoice: "in_1234", lines: custom_lines, refund_amount: 5_00, expand: ["refunds.refund.charge"]},
      {}
    ).returns(credit_note)

    charge.refund!(5_00, lines: custom_lines)
    assert_equal 5_00, charge.reload.amount_refunded
  end
end
