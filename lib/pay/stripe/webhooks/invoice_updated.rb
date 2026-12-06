module Pay
  module Stripe
    module Webhooks
      class InvoiceUpdated
        def call(event)
          # Grab the invoice from the event
          invoice = event.data.object

          # Find the corresponding subscription_id
          subscription_id = invoice.parent.try(:subscription_details).try(:subscription)

          # Not all invoices have a subscription - could be a one-time or manual payment
          return if subscription_id.blank?

          # Grab the local subscription
          subscription = Pay::Subscription.find_by_processor_and_id(:stripe, subscription_id)

          # Return if we don't have a corresponding subscription
          return unless subscription

          # Grab the local latest_invoice from the subscription stripe_object
          # It may be an expanded object, a bare ID, or nil for a subscription that hasn't been invoiced yet
          latest_invoice = subscription.stripe_object.try(:latest_invoice)
          latest_invoice_id = latest_invoice.try(:id) || latest_invoice

          # Compare the local invoice id to the event invoice id and sync if they are the same
          if latest_invoice_id.to_s == invoice.id.to_s
            subscription = Pay::Stripe::Subscription.sync(subscription_id, stripe_account: event.try(:account), customer: subscription.customer) || subscription
          end

          if Pay::Stripe.apply_payment_method_to_subscriptions && just_paid?(event) && invoice.collection_method != "send_invoice"
            keep_payment_method_on_customer(invoice, subscription)
          end
        end

        private

        def just_paid?(event)
          event.data.object.status == "paid" && event.data.previous_attributes.to_hash.key?(:status)
        end

        # A customer can pay an open invoice with a new card on Stripe's hosted invoice page. Stripe attaches it to
        # the customer without making it their default. Make it the default, unless the customer's default is the
        # newer card, as when this payment's webhook arrives after the customer changed their card.
        #
        # Then clear any payment method the subscription still has of its own, as one from before the option was
        # turned on, so its next invoices charge the customer's default too.
        def keep_payment_method_on_customer(invoice, subscription)
          pay_customer = subscription.customer
          client = Pay::Stripe.client(customer: pay_customer)
          options = {stripe_account: pay_customer.stripe_account}.compact
          payment_intent_id = client.v1.invoice_payments.list({invoice: invoice.id, status: :paid}, options).first&.payment&.payment_intent
          return unless payment_intent_id

          payment_method = client.v1.payment_intents.retrieve(payment_intent_id, {expand: ["payment_method"]}, options).payment_method
          return unless payment_method.try(:customer) == pay_customer.processor_id

          make_default_unless_older(payment_method, pay_customer)
          subscription.update_payment_method("") if subscription.payment_method_id?
        rescue ::Stripe::StripeError, Pay::Error => e
          Rails.logger.info "Keeping the payment method of invoice #{invoice.id} on the customer failed: #{e.message}"
        end

        def make_default_unless_older(payment_method, pay_customer)
          return if payment_method.id == pay_customer.default_payment_method&.processor_id

          default = pay_customer.api_record(expand: ["invoice_settings.default_payment_method"]).invoice_settings.default_payment_method
          return if default && default.created >= payment_method.created

          pay_customer.update_default_payment_method(payment_method.id)
        end
      end
    end
  end
end
