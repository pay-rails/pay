require "test_helper"

class Pay::PaddleClassic::ChargeTest < ActiveSupport::TestCase
  setup do
    @pay_customer = pay_customers(:paddle_classic)
  end

  test "paddle classic can get paddle charge" do
    charge = create_charge(processor_id: "11018517")
    paddle_charge = charge.api_record
    assert_equal charge.processor_id, paddle_charge[:id].to_s
  end

  test "paddle classic can fully refund a transaction" do
    charge = create_charge(processor_id: "11018517")
    charge.refund!
    assert_equal 119, charge.amount_refunded
  end

  test "paddle classic refunds in the currency's main unit" do
    charge = create_charge(processor_id: "11018517")
    ::Paddle::Classic::PaymentsResource.any_instance.stubs(:list).returns(stub(total: 1, data: [paddle_payment(11018517)]))
    ::Paddle::Classic::PaymentsResource.any_instance.expects(:refund).with(order_id: "15134577-11018517", amount: 1.19)
    charge.refund!
  end

  test "paddle classic refunds the charge's own payment, not the latest one" do
    charge = create_charge(processor_id: "11018517")
    ::Paddle::Classic::PaymentsResource.any_instance.stubs(:list).with(subscription_id: "3576390", is_paid: 1).returns(stub(total: 2, data: [paddle_payment(11018517), paddle_payment(11018600)]))
    ::Paddle::Classic::PaymentsResource.any_instance.expects(:refund).with(order_id: "15134577-11018517", amount: 1.19)
    charge.refund!
  end

  test "paddle classic looks up payments on the charge's own subscription" do
    subscription = @pay_customer.subscriptions.create!(name: "other", processor_id: "123", processor_plan: "594470", status: "active")
    charge = create_charge(processor_id: "11018517", subscription: subscription)
    ::Paddle::Classic::PaymentsResource.any_instance.stubs(:list).with { |params| params[:subscription_id] == "123" }.returns(stub(total: 1, data: [paddle_payment(11018517)]))
    ::Paddle::Classic::PaymentsResource.any_instance.expects(:refund).with(order_id: "15134577-11018517", amount: 1.19)
    assert_equal 11018517, charge.api_record[:id]
    charge.refund!
  end

  test "paddle classic cannot refund a transaction without payment" do
    charge = create_charge(processor_id: "does-not-exist")
    ::Paddle::Classic::PaymentsResource.any_instance.expects(:refund).never
    error = assert_raises(Pay::PaddleClassic::Error) { charge.refund! }
    assert_equal "Payment not found", error.message
    assert_nil charge.reload.amount_refunded
  end

  test "paddle classic doesn't refund when the receipt URL isn't for the charge's payment" do
    charge = create_charge(processor_id: "11018517")
    ::Paddle::Classic::PaymentsResource.any_instance.expects(:refund).never

    [nil, paddle_payment(11018600)[:receipt_url]].each do |receipt_url|
      ::Paddle::Classic::PaymentsResource.any_instance.stubs(:list).returns(stub(data: [{id: 11018517, receipt_url: receipt_url}]))
      error = assert_raises(Pay::PaddleClassic::Error) { charge.refund! }
      assert_match "Order ID not found", error.message
    end
    assert_nil charge.reload.amount_refunded
  end

  private

  def paddle_payment(id)
    {id: id, receipt_url: "https://my.paddle.com/receipt/15134577-#{id}/58042319-chre8cc7b3d10d5-1696e20c8b"}
  end

  def create_charge(processor_id:, subscription: nil)
    @pay_customer.charges.create!(
      processor_id: processor_id,
      subscription: subscription,
      amount: 119,
      payment_method_type: "card",
      paddle_receipt_url: "https://my.paddle.com/receipt/15124577-11018517/57042319-chre8cc6b3d11d5-1696e10c7c",
      created_at: Time.zone.now
    )
  end
end
