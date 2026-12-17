module Pay
  module Stripe
    module Webhooks
      class PaymentIntentSucceeded
        def call(event)
          object = event.data.object
          pay_charge = Pay::Stripe::Charge.sync_payment_intent(object.id, stripe_account: event.try(:account), customer: Pay::Stripe.find_pay_customer(object.customer))
          return unless pay_charge

          # Existing webhook endpoints may not subscribe to charge.captured.
          options = object.payment_method_options&.[](pay_charge.payment_method_type)
          capture_method = options&.[](:capture_method) || object.capture_method
          pay_charge.send_receipt_if_captured if %w[manual manual_preferred].include?(capture_method)
        end
      end
    end
  end
end
