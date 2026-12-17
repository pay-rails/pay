require "test_helper"

class Pay::UserMailerTest < ActionMailer::TestCase
  setup do
    @charge = pay_charges(:stripe)
    @pay_customer = @charge.customer
    @user = @pay_customer.owner
    @user.update(extra_billing_info: "extra billing info")

    @charge.update stripe_invoice: json_fixture("stripe/invoice")
  end

  test "from address with Pay.support_email" do
    Pay.stubs(:support_email).returns("pay@test.org")
    assert_equal "pay@test.org", Pay::ApplicationMailer.default_from_address
  end

  test "from address fallback to ::ApplicationMailer.default_params" do
    Pay.stubs(:support_email).returns(nil)
    assert_equal "from@example.com", Pay::ApplicationMailer.default_from_address
  end

  test "receipt" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_charge: @charge).receipt

    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.receipt.subject", application: Pay.application_name), email.subject
  end

  test "render receipt with missing support email" do
    Pay.stubs(:support_email).returns(nil)
    assert_nothing_raised do
      @charge.receipt
    end
  end

  test "attaches the receipt and invoice PDFs to the receipt email" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_charge: @charge).receipt

    assert_equal [@charge.receipt_filename, @charge.invoice_filename], email.attachments.map(&:filename)
  end

  test "attaches only the receipt PDF when attach_invoice_to_receipt is false" do
    Pay.stubs(:attach_invoice_to_receipt).returns(false)
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_charge: @charge).receipt

    assert_equal [@charge.receipt_filename], email.attachments.map(&:filename)
  end

  class CustomRefundMailer < Pay::UserMailer
    self.mailer_name = "pay/user_mailer"

    def refund
      mail mail_arguments
    end
  end

  test "custom refund actions can render the inherited templates with an individual amount" do
    @charge.update!(amount_refunded: 800)
    email = CustomRefundMailer.with(pay_customer: @pay_customer, pay_charge: @charge, refund_amount: 300).refund
    expected = Pay::Currency.format(300, currency: @charge.currency)
    assert_includes email.text_part.decoded, "Amount: #{expected}"
    assert_includes email.html_part.decoded, "Amount: #{expected}"
  end

  test "refund" do
    @charge.update!(amount_refunded: 500)
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_charge: @charge).refund

    assert_includes email.text_part.decoded, "Amount: #{@charge.amount_refunded_with_currency}"
    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.refund.subject", application: Pay.application_name), email.subject
  end

  test "subscription_renewing" do
    time = Time.current
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_subscription: Pay::Subscription.new, date: time).subscription_renewing

    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.subscription_renewing.subject", application: Pay.application_name),
      email.subject
    assert_includes email.html_part.decoded, I18n.l(time.to_date, format: :long)
  end

  test "payment_action_required" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer, payment_intent_id: "x", pay_subscription: Pay::Subscription.new).payment_action_required

    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.payment_action_required.subject", application: Pay.application_name), email.subject
    assert_includes email.html_part.decoded, Pay::Engine.instance.routes.url_helpers.payment_path("x")
    refute_includes email.html_part.decoded, "stripe_account"
  end

  test "payment_action_required links to the payment on the connected account" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer, payment_intent_id: "x", stripe_account: "acct_123", pay_subscription: Pay::Subscription.new).payment_action_required

    assert_includes email.html_part.decoded, Pay::Engine.instance.routes.url_helpers.payment_path("x", stripe_account: "acct_123")
    assert_includes email.text_part.decoded, Pay::Engine.instance.routes.url_helpers.payment_path("x", stripe_account: "acct_123")
  end

  test "receipt with no extra billing info column" do
    team = teams(:one)
    @pay_customer.update!(owner: team)
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_charge: @charge).receipt

    assert_equal [team.owner.email], email.to
    assert_equal I18n.t("pay.user_mailer.receipt.subject", application: Pay.application_name), email.subject
  end

  test "refund with no extra billing info column" do
    team = teams(:one)
    @pay_customer.update!(owner: team)
    email = Pay::UserMailer.with(pay_customer: @pay_customer, pay_charge: @charge).refund

    assert_equal [team.owner.email], email.to
    assert_equal I18n.t("pay.user_mailer.refund.subject", application: Pay.application_name), email.subject
  end

  test "subscription_trial_will_end" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer).subscription_trial_will_end

    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.subscription_trial_will_end.subject", application: Pay.application_name), email.subject
    assert_includes email.html_part.decoded, "trial is ending soon"
  end

  test "subscription_trial_ended" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer).subscription_trial_ended

    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.subscription_trial_ended.subject", application: Pay.application_name), email.subject
    assert_includes email.html_part.decoded, "trial has ended"
  end

  test "subscription payment failed" do
    email = Pay::UserMailer.with(pay_customer: @pay_customer).payment_failed

    assert_equal [@user.email], email.to
    assert_equal I18n.t("pay.user_mailer.payment_failed.subject", application: Pay.application_name), email.subject
    assert_includes email.html_part.decoded, "payment was declined"
  end
end
