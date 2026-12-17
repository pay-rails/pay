require "test_helper"

class Pay::PaymentsControllerTest < EngineIntegrationTest
  test "shows a payment on the platform account" do
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_123", {}, {}).returns(fake_payment_intent)

    get payment_path("pi_123")

    assert_response :success
    assert_includes response.body, %(data-payment-intent-public-key-value="#{Pay::Stripe.public_key}")
    assert_includes response.body, %(data-payment-intent-stripe-account-value="")
    assert_includes response.body, %(data-payment-intent-setup-intent-value="false")
    refute_includes response.body[response.body.index("<script")..], "<%"
  end

  test "shows a payment on a connected account" do
    ::Stripe::PaymentIntentService.any_instance.expects(:retrieve).with("pi_123", {}, {stripe_account: "acct_123"}).returns(fake_payment_intent)

    get payment_path("pi_123", stripe_account: "acct_123")

    assert_response :success
    assert_includes response.body, %(data-payment-intent-stripe-account-value="acct_123")
  end

  test "shows a setup intent" do
    setup_intent = ::Stripe::SetupIntent.construct_from(id: "seti_123", object: "setup_intent", status: "requires_action", client_secret: "seti_123_secret", customer: "cus_123")
    ::Stripe::SetupIntentService.any_instance.expects(:retrieve).with("seti_123", {}, {}).returns(setup_intent)

    get payment_path("seti_123")

    assert_response :success
    assert_includes response.body, %(data-payment-intent-setup-intent-value="true")
    assert_includes response.body, I18n.t("pay.setup_intent.requires_action.header")
  end

  test "back link keeps a same-site path with its query string" do
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(fake_payment_intent)

    get payment_path("pi_123", back: "/billing?tab=invoices")

    assert_select "a[href=?]", "/billing?tab=invoices"
  end

  test "back link falls back to root for an external URL" do
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(fake_payment_intent)

    get payment_path("pi_123", back: "https://evil.example.com/phish")

    assert_select "a[href=?]", "/"
  end

  test "back link keeps a same-host https URL" do
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(fake_payment_intent)

    get payment_path("pi_123", back: "https://www.example.com/billing?tab=invoices")

    assert_select "a[href=?]", "https://www.example.com/billing?tab=invoices"
  end

  test "back link falls back to root for a javascript URL on the same host" do
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(fake_payment_intent)

    get payment_path("pi_123", back: "javascript://www.example.com/%0aalert(1)")

    assert_select "a[href=?]", "/"
  end

  test "back link falls back to root for a malformed URL" do
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).returns(fake_payment_intent)

    get payment_path("pi_123", back: "http://[bad")

    assert_response :success
    assert_select "a[href=?]", "/"
  end

  test "redirects with the Stripe error message when the payment cannot be found" do
    ::Stripe::PaymentIntentService.any_instance.stubs(:retrieve).raises(::Stripe::InvalidRequestError.new("No such payment_intent: 'pi_missing'", "id"))

    get payment_path("pi_missing")

    assert_redirected_to "/"
    assert_equal "No such payment_intent: 'pi_missing'", flash[:alert]
  end

  test "is not found when Stripe is not enabled" do
    # Load the routes before disabling Stripe so later tests still have the webhook route.
    path = payment_path("pi_123")
    Pay::Stripe.stubs(:enabled?).returns(false)

    get path

    assert_response :not_found
  end

  private

  def fake_payment_intent
    ::Stripe::PaymentIntent.construct_from(id: "pi_123", object: "payment_intent", amount: 10_00, currency: "usd", status: "requires_action", client_secret: "pi_123_secret", customer: "cus_123")
  end
end
