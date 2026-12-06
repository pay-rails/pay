module Pay
  module Stripe
    module Webhooks
      class SubscriptionUpdated
        def call(event)
          pay_subscription = Pay::Stripe::Subscription.sync(event.data.object.id, stripe_account: event.try(:account), customer: Pay::Stripe.find_pay_customer(event.data.object.customer))
          save_payment_method_on_subscription(pay_subscription) if pay_subscription && Pay::Stripe.apply_payment_method_to_subscriptions
        end

        private

        # Stripe Checkout can't set payment_settings, and Stripe refuses updates while a subscription is incomplete,
        # so this waits for the first event after the subscription starts
        def save_payment_method_on_subscription(pay_subscription)
          subscription = pay_subscription.api_record
          return if subscription.payment_settings&.save_default_payment_method == "on_subscription"
          return unless subscription.collection_method == "charge_automatically"
          return if subscription.status.in?(%w[incomplete incomplete_expired canceled])

          pay_subscription.save_payment_method_on_subscription
        rescue Pay::Error => e
          Rails.logger.info "Saving payment methods on #{pay_subscription.processor_id} failed: #{e.message}"
        end
      end
    end
  end
end
