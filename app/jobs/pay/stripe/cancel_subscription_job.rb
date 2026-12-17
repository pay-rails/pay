module Pay
  module Stripe
    class CancelSubscriptionJob < Pay::ApplicationJob
      retry_on Pay::Stripe::Error, wait: :polynomially_longer, attempts: 10

      def perform(subscription_id)
        subscription = Pay::Stripe::Subscription.cancelable.find_by(id: subscription_id)
        return if !subscription || subscription.owner

        subscription.cancel_now!
      rescue Pay::Stripe::Error => error
        # Stripe may have canceled it even though we missed the response and webhook.
        raise unless error.cause.is_a?(::Stripe::InvalidRequestError)

        subscription.sync!
        raise if subscription.cancel_on_destroy?
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_stripe_cancel_subscription_job, Pay::Stripe::CancelSubscriptionJob
