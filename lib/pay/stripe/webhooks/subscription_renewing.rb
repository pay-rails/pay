module Pay
  module Stripe
    module Webhooks
      class SubscriptionRenewing
        # Handles `invoice.upcoming` webhook from Stripe
        # Occurs X number of days before a subscription is scheduled to create an invoice that is automatically charged—where X is determined by your subscriptions settings. Note: The received Invoice object will not have an invoice ID.

        def call(event)
          invoice = event.data.object
          return unless (next_payment_attempt = invoice[:next_payment_attempt])

          subscription_id = invoice[:parent].try(:subscription_details).try(:subscription)
          return unless subscription_id

          pay_subscription = Pay::Subscription.find_by_processor_and_id(:stripe, subscription_id)
          return unless pay_subscription

          price_id = renewal_price_id(invoice, pay_subscription)
          return if price_id.blank?

          price = Pay::Stripe.client(customer: pay_subscription.customer).v1.prices.retrieve(price_id, {}, {stripe_account: event.try(:account)}.compact)
          if Pay.send_email?(:subscription_renewing, pay_subscription, price)
            Pay.mailer.with(
              pay_customer: pay_subscription.customer,
              pay_subscription: pay_subscription,
              date: Time.zone.at(next_payment_attempt)
            ).subscription_renewing.deliver_later
          end
        end

        private

        def renewal_price_id(invoice, pay_subscription)
          invoice.lines.each do |line|
            details = line[:parent].try(:subscription_item_details)
            next unless details && details[:subscription] == pay_subscription.processor_id && !details[:proration]

            price_id = line[:pricing].try(:price_details).try(:price)
            return price_id if price_id.present?
          end

          # The renewal line may be beyond the page included in the webhook.
          pay_subscription.processor_plan if invoice.lines.try(:has_more)
        end
      end
    end
  end
end
